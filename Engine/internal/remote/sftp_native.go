package remote

import (
	"bytes"
	"context"
	"errors"
	"net"
	"os"
	"os/user"
	"strconv"
	"strings"
	"time"

	sftpprotocol "github.com/pkg/sftp"
	"github.com/rclone/rclone/backend/sftp"
	"github.com/rclone/rclone/fs/config/configmap"
	"github.com/rclone/rclone/fs/config/configstruct"
	"github.com/rclone/rclone/fs/config/obscure"
	"github.com/rclone/rclone/lib/env"
	sshagent "github.com/xanzy/ssh-agent"
	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"
)

// rclone's native connection is private and its Move has a destructive fallback.
// Pool sessions use separate authenticated connections so a canceled lease can
// close its own transport without affecting rclone or other active commits.
func nativeSFTPPosixMove(ctx context.Context, options configmap.Simple, root, source, destination string, preflight func(context.Context) error) error {
	session, err := openNativeSFTPCommitSession(ctx, options, root)
	if err != nil {
		return err
	}
	defer session.close()
	stop := context.AfterFunc(ctx, session.close)
	defer stop()
	return sftpPosixMove(session.client, session.root, source, destination, session.encoding, func() error {
		if preflight == nil {
			return nil
		}
		return preflight(ctx)
	})
}

func openNativeSFTPCommitSession(ctx context.Context, options configmap.Simple, root string) (*sftpCommitSession, error) {
	ctx, cancel := context.WithTimeout(ctx, time.Minute)
	defer cancel()
	var opt sftp.Options
	if err := configstruct.Set(options, &opt); err != nil {
		return nil, remoteError("configure SFTP commit", err)
	}
	if opt.Port == "" {
		opt.Port = "22"
	}
	if opt.User == "" {
		current, err := user.Current()
		if err != nil {
			return nil, remoteError("configure SFTP user", err)
		}
		opt.User = current.Username
	}
	// Do not silently bypass a configured proxy to reach a different endpoint.
	if opt.SocksProxy != "" || opt.HTTPProxy != "" {
		return nil, ErrUnsupported
	}
	settings, cleanup, err := nativeSFTPSSHConfig(ctx, &opt)
	if err != nil {
		return nil, remoteError("authenticate SFTP commit", err)
	}
	defer cleanup()
	address := net.JoinHostPort(opt.Host, opt.Port)
	connection, err := (&net.Dialer{Timeout: 10 * time.Second}).DialContext(ctx, "tcp", address)
	if err != nil {
		return nil, remoteError("connect SFTP commit", err)
	}
	owned := &sftpCommitSession{closeResources: func() { _ = connection.Close() }}
	ready := false
	defer func() {
		if !ready {
			owned.close()
		}
	}()
	stop := context.AfterFunc(ctx, owned.close)
	defer stop()
	deadline, _ := ctx.Deadline()
	if err := connection.SetDeadline(deadline); err != nil {
		return nil, remoteError("bound SFTP commit", err)
	}
	transport, channels, requests, err := ssh.NewClientConn(connection, address, settings)
	if err != nil {
		return nil, remoteError("connect SFTP commit", err)
	}
	client := ssh.NewClient(transport, channels, requests)
	session, err := client.NewSession()
	if err != nil {
		return nil, remoteError("open SFTP commit", err)
	}
	for _, value := range opt.SetEnv {
		name, value, ok := strings.Cut(value, "=")
		if !ok {
			return nil, ErrUnsupported
		}
		if err := session.Setenv(name, value); err != nil {
			return nil, remoteError("configure SFTP session", err)
		}
	}
	input, err := session.StdinPipe()
	if err != nil {
		return nil, remoteError("open SFTP commit", err)
	}
	output, err := session.StdoutPipe()
	if err != nil {
		return nil, remoteError("open SFTP commit", err)
	}
	if opt.ServerCommand != "" {
		err = session.Start(opt.ServerCommand)
	} else {
		err = session.RequestSubsystem(opt.Subsystem)
	}
	if err != nil {
		return nil, remoteError("start SFTP commit", err)
	}
	protocol, err := sftpprotocol.NewClientPipe(output, input)
	if err != nil {
		return nil, remoteError("connect SFTP commit", err)
	}
	owned.client = protocol
	if err := owned.initialize(root, opt.Enc); err != nil {
		return nil, err
	}
	stop()
	if err := ctx.Err(); err != nil {
		return nil, remoteError("initialize SFTP commit", err)
	}
	// Deadlines belong to leases, never to the lifetime of a reusable client.
	if err := connection.SetDeadline(time.Time{}); err != nil {
		return nil, remoteError("initialize SFTP commit", err)
	}
	ready = true
	return owned, nil
}

// Match the configured native authentication and trust policy. Errors at the
// call boundary are sanitized; no key material/password is logged or placed in
// command arguments. Agent sockets are owned only for this commit and closed.
func nativeSFTPSSHConfig(ctx context.Context, opt *sftp.Options) (*ssh.ClientConfig, func(), error) {
	cleanup := func() {}
	fail := func(err error) (*ssh.ClientConfig, func(), error) { cleanup(); return nil, func() {}, err }
	settings := &ssh.ClientConfig{User: opt.User, Timeout: 10 * time.Second}
	settings.Config.SetDefaults()
	if len(opt.Ciphers) != 0 {
		settings.Ciphers = opt.Ciphers
	}
	if len(opt.KeyExchange) != 0 {
		settings.KeyExchanges = opt.KeyExchange
	}
	if len(opt.MACs) != 0 {
		settings.MACs = opt.MACs
	}
	if opt.UseInsecureCipher {
		settings.Ciphers = append(settings.Ciphers, "aes128-cbc", "aes192-cbc", "aes256-cbc", "3des-cbc")
		settings.KeyExchanges = append(settings.KeyExchanges, "diffie-hellman-group-exchange-sha1", "diffie-hellman-group-exchange-sha256")
	}
	settings.HostKeyAlgorithms = opt.HostKeyAlgorithms
	if opt.KnownHostsFile != "" && opt.KnownHostsFile != "none" {
		callback, err := knownhosts.New(env.ShellExpand(opt.KnownHostsFile))
		if err != nil {
			return fail(err)
		}
		settings.HostKeyCallback = callback
	} else if len(opt.HostKeys) != 0 && !opt.PinHostKey {
		var keys []ssh.PublicKey
		for _, value := range opt.HostKeys {
			key, _, _, _, err := ssh.ParseAuthorizedKey([]byte(value))
			if err != nil {
				return fail(err)
			}
			if _, certificate := key.(*ssh.Certificate); certificate {
				return fail(ErrUnsupported)
			}
			keys = append(keys, key)
			if len(opt.HostKeyAlgorithms) == 0 {
				if key.Type() == ssh.KeyAlgoRSA {
					settings.HostKeyAlgorithms = append(settings.HostKeyAlgorithms, ssh.KeyAlgoRSASHA512, ssh.KeyAlgoRSASHA256)
				}
				settings.HostKeyAlgorithms = append(settings.HostKeyAlgorithms, key.Type())
			}
		}
		settings.HostKeyCallback = func(_ string, _ net.Addr, offered ssh.PublicKey) error {
			for _, key := range keys {
				if bytes.Equal(key.Marshal(), offered.Marshal()) {
					return nil
				}
			}
			return errors.New("SSH host key mismatch")
		}
	} else {
		return fail(errors.New("SSH host key validation is required"))
	}
	keyFile := env.ShellExpand(opt.KeyFile)
	if (opt.Pass == "" && keyFile == "" && opt.KeyPem == "") || opt.KeyUseAgent {
		agent, connection, err := sshagent.New()
		if err != nil {
			return fail(err)
		}
		// Pageant's adapter returns no net.Conn on Windows.
		if connection != nil {
			stop := context.AfterFunc(ctx, func() { _ = connection.Close() })
			cleanup = func() { stop(); _ = connection.Close() }
			if deadline, ok := ctx.Deadline(); ok {
				_ = connection.SetDeadline(deadline)
			}
		}
		signers, err := agent.Signers()
		if err != nil {
			return fail(err)
		}
		if keyFile != "" {
			public, err := os.ReadFile(keyFile + ".pub")
			if errors.Is(err, os.ErrNotExist) {
				public, err = os.ReadFile(keyFile)
			}
			if err != nil {
				return fail(err)
			}
			key, _, _, _, err := ssh.ParseAuthorizedKey(public)
			if err != nil {
				return fail(err)
			}
			var selected []ssh.Signer
			for _, signer := range signers {
				if bytes.Equal(key.Marshal(), signer.PublicKey().Marshal()) {
					selected = append(selected, signer)
				}
			}
			if len(selected) == 0 {
				return fail(errors.New("private key not found in SSH agent"))
			}
			signers = selected
		}
		settings.Auth = append(settings.Auth, ssh.PublicKeys(signers...))
	}
	if (keyFile != "" && !opt.KeyUseAgent) || opt.KeyPem != "" {
		var private []byte
		var err error
		if opt.KeyPem != "" {
			value, decodeErr := strconv.Unquote("\"" + opt.KeyPem + "\"")
			err = decodeErr
			private = []byte(value)
		} else {
			private, err = os.ReadFile(keyFile)
		}
		if err != nil {
			return fail(err)
		}
		var signer ssh.Signer
		if opt.KeyFilePass != "" {
			password, err := obscure.Reveal(opt.KeyFilePass)
			if err != nil {
				return fail(err)
			}
			signer, err = ssh.ParsePrivateKeyWithPassphrase(private, []byte(password))
			if err != nil {
				return fail(err)
			}
		} else {
			signer, err = ssh.ParsePrivateKey(private)
			if err != nil {
				return fail(err)
			}
		}
		if opt.PubKeyFile != "" || opt.PubKey != "" {
			public := []byte(opt.PubKey)
			if opt.PubKey == "" {
				public, err = os.ReadFile(env.ShellExpand(opt.PubKeyFile))
			}
			if err != nil {
				return fail(err)
			}
			key, _, _, _, err := ssh.ParseAuthorizedKey(public)
			if err != nil {
				return fail(err)
			}
			certificate, ok := key.(*ssh.Certificate)
			if !ok {
				return fail(errors.New("public key is not an SSH certificate"))
			}
			signer, err = ssh.NewCertSigner(certificate, signer)
			if err != nil {
				return fail(err)
			}
		}
		settings.Auth = append(settings.Auth, ssh.PublicKeys(signer))
	}
	if opt.Pass != "" {
		password, err := obscure.Reveal(opt.Pass)
		if err != nil {
			return fail(err)
		}
		settings.Auth = append(settings.Auth, ssh.Password(password), ssh.KeyboardInteractive(func(_ string, _ string, questions []string, _ []bool) ([]string, error) {
			answers := make([]string, len(questions))
			for index := range answers {
				answers[index] = password
			}
			return answers, nil
		}))
	}
	return settings, cleanup, nil
}

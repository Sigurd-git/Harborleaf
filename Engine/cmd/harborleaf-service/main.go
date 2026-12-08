package main

import (
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"runtime/pprof"
	"strings"
	"sync"
	"syscall"
	"time"
	"unicode/utf8"

	"github.com/Sigurd-git/harborleaf/engine/internal/attachmentarchive"
	"github.com/Sigurd-git/harborleaf/engine/internal/nfsserver"
	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
	"github.com/Sigurd-git/harborleaf/engine/internal/store"
)

type configuration struct {
	Version              int           `json:"version"`
	VolumeID             string        `json:"volumeID"`
	Identity             string        `json:"identity"`
	StorePath            string        `json:"storePath"`
	MountPath            string        `json:"mountPath"`
	ExportName           string        `json:"exportName,omitempty"`
	Token                string        `json:"token"`
	ReadOnly             bool          `json:"readOnly"`
	IgnoreFinderMetadata bool          `json:"ignoreFinderMetadata,omitempty"`
	CacheBytes           int64         `json:"cacheBytes"`
	MinFreeBytes         int64         `json:"minFreeBytes"`
	DirectoryTTLSeconds  int           `json:"directoryTTLSeconds"`
	Transfers            int           `json:"transfers"`
	ReadAheadBytes       int64         `json:"readAheadBytes,omitempty"`
	Remote               remote.Config `json:"remote"`
}
type action struct {
	Action       string           `json:"action"`
	Path         string           `json:"path"`
	Source       string           `json:"source"`
	OperationID  string           `json:"operationID"`
	Resolution   string           `json:"resolution"`
	ServerSHA256 string           `json:"serverSHA256,omitempty"`
	LocalSHA256  string           `json:"localSHA256,omitempty"`
	Merge        *store.TextMerge `json:"merge,omitempty"`
}

type connections struct {
	net.Listener
	mu     sync.Mutex
	active map[net.Conn]bool
}

func (l *connections) Accept() (net.Conn, error) {
	c, e := l.Listener.Accept()
	if e != nil {
		return nil, e
	}
	t := &tracked{Conn: c, owner: l}
	l.mu.Lock()
	l.active[t] = true
	l.mu.Unlock()
	return t, nil
}
func (l *connections) Close() error {
	e := l.Listener.Close()
	l.mu.Lock()
	var active []net.Conn
	for c := range l.active {
		active = append(active, c)
	}
	l.active = map[net.Conn]bool{}
	l.mu.Unlock()
	for _, c := range active {
		c.Close()
	}
	return e
}

type tracked struct {
	net.Conn
	owner *connections
}

func (c *tracked) Close() error {
	e := c.Conn.Close()
	c.owner.mu.Lock()
	delete(c.owner.active, c)
	c.owner.mu.Unlock()
	return e
}

func main() {
	if e := run(); e != nil {
		log.Printf("Harborleaf 服务停止：%v", e)
		os.Exit(1)
	}
}
func run() error {
	if len(os.Args) == 2 && (os.Args[1] == "archive-transfer" || os.Args[1] == "attachment-archive") {
		ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
		defer stop()
		if os.Args[1] == "attachment-archive" {
			return attachmentArchiveCommand(ctx, os.Stdin, os.Stdout)
		}
		return attachmentarchive.TransferCommand(ctx, os.Stdin, os.Stdout)
	}
	if len(os.Args) > 1 && (os.Args[1] == "image-advice" || os.Args[1] == "text-advice" || os.Args[1] == "model-catalog") {
		ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
		defer stop()
		if os.Args[1] == "model-catalog" {
			return modelCatalogCommand(ctx, os.Args[2:], os.Stdout)
		}
		if os.Args[1] == "text-advice" {
			return textAdviceCommand(ctx, os.Args[2:], os.Stdin, os.Stdout)
		}
		return imageAdviceCommand(ctx, os.Args[2:], os.Stdin, os.Stdout)
	}
	if len(os.Args) > 1 && !strings.HasPrefix(os.Args[1], "-") {
		return profileCommand(os.Args[1:])
	}
	return runEngine(os.Stdin, flag.CommandLine, os.Args[1:])
}

func runEngine(input io.Reader, flags *flag.FlagSet, args []string) (failure error) {
	nfsPort := flags.Int("nfs-port", 0, "loopback NFS port")
	controlPort := flags.Int("control-port", 0, "loopback control port")
	exportName := flags.String("export-name", "", "friendly NFS export alias (must match private configuration when both are set)")
	failpoint := flags.String("test-failpoint", "", "isolated test crash boundary")
	profilePath := flags.String("test-cpu-profile", "", "isolated benchmark CPU profile file")
	rebindSharedDirectory := flags.Bool("rebind-shared-directory", false, "verify cached bytes against an explicitly confirmed shared directory and exit")
	probe := flags.Bool("probe-connection", false, "test configured remote root access without mounting or opening the local store")
	if err := flags.Parse(args); err != nil {
		return err
	}
	startupCode := "configuration"
	ready := false
	defer func() {
		if failure == nil || *rebindSharedDirectory || ready {
			return
		}
		code := startupCode
		if remoteCode := remote.DiagnosticCode(failure); remoteCode != "" && startupCode != "service_start" {
			code = remoteCode
		}
		if *probe {
			_ = json.NewEncoder(os.Stdout).Encode(map[string]any{"ok": false, "code": code})
		} else {
			log.Printf("HARBORLEAF_STARTUP %s", code)
		}
		failure = fmt.Errorf("connection startup failed: %s", code)
	}()
	if *rebindSharedDirectory {
		defer func() {
			if failure != nil {
				code := sharedDirectoryFailureCode(failure)
				report := map[string]any{"ok": false, "code": code}
				// Only the cached relative path and a fixed reason leave the
				// process; the underlying remote error never does.
				var mismatch *store.RebindMismatchError
				if errors.As(failure, &mismatch) {
					report["reason"] = mismatch.Reason
					report["path"] = truncateReportedPath(mismatch.Path)
				}
				_ = json.NewEncoder(os.Stdout).Encode(report)
				// Configuration and network diagnostics can contain private data.
				failure = fmt.Errorf("shared directory recovery failed: %s", code)
			}
		}()
	}
	if *profilePath != "" {
		profile, err := os.OpenFile(*profilePath, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
		if err != nil {
			return err
		}
		if err = pprof.StartCPUProfile(profile); err != nil {
			profile.Close()
			return err
		}
		defer func() { pprof.StopCPUProfile(); profile.Close() }()
	}
	if !*probe && !*rebindSharedDirectory && (*nfsPort < 1 || *nfsPort > 65535 || *controlPort < 1 || *controlPort > 65535 || *nfsPort == *controlPort) {
		return errors.New("invalid service ports")
	}
	var config configuration
	decoder := json.NewDecoder(io.LimitReader(input, 1<<20))
	decoder.DisallowUnknownFields()
	if e := decoder.Decode(&config); e != nil {
		return fmt.Errorf("读取私有配置失败: %w", e)
	}
	if config.Version != 2 {
		return errors.New("invalid configuration version")
	}
	if *probe {
		if *rebindSharedDirectory {
			return errors.New("incompatible maintenance options")
		}
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		b, err := remote.New(ctx, config.Remote)
		if err != nil {
			return err
		}
		defer b.Close()
		startupCode = "directory"
		root, err := b.Stat(ctx, "")
		if err != nil {
			return err
		}
		if !root.Exists || !root.IsDir {
			return remote.ErrNotFound
		}
		if _, err = b.List(ctx, ""); err != nil {
			return err
		}
		return json.NewEncoder(os.Stdout).Encode(map[string]any{"ok": true, "code": "ok"})
	}
	if len(config.Token) < 32 || config.Identity == "" || config.StorePath == "" {
		return errors.New("invalid service configuration")
	}
	if e := config.setExportName(*exportName); e != nil {
		return e
	}
	if *rebindSharedDirectory {
		if e := config.validateSharedDirectoryRecovery(); e != nil {
			return e
		}
	}
	opts := store.Options{Path: config.StorePath, Volume: config.VolumeID, Identity: config.Identity, RemoteKind: config.Remote.Kind, ReadOnly: config.ReadOnly, IgnoreFinderMetadata: config.IgnoreFinderMetadata && !*rebindSharedDirectory, CacheBytes: config.CacheBytes, MinFreeBytes: config.MinFreeBytes, DirectoryTTL: time.Duration(config.DirectoryTTLSeconds) * time.Second, Transfers: config.Transfers, ReadAheadBytes: config.ReadAheadBytes}
	if *failpoint != "" {
		opts.Failpoint = func(boundary string) {
			if boundary == *failpoint {
				log.Printf("TEST crash boundary: %s", boundary)
				os.Exit(91)
			}
		}
	}
	startupCode = "service_start"
	s, e := store.Open(opts)
	if e != nil {
		return e
	}
	defer s.Close()
	if *rebindSharedDirectory {
		ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
		defer cancel()
		ctx, timeout := context.WithTimeout(ctx, 30*time.Minute)
		defer timeout()
		verification, err := s.RebindSharedDirectory(ctx, func(ctx context.Context) (remote.Backend, error) { return remote.New(ctx, config.Remote) })
		if err != nil {
			return err
		}
		if err = s.Close(); err != nil {
			// The identity transaction is already durably committed. A later
			// checkpoint error must not report that recovery left it unchanged.
			log.Print("共享目录身份已保存；关闭缓存时检查点未完成")
		}
		return json.NewEncoder(os.Stdout).Encode(struct {
			OK bool `json:"ok"`
			store.SharedDirectoryVerification
		}{true, verification})
	}
	startupCode = "directory"
	if e = s.Start(func(ctx context.Context) (remote.Backend, error) {
		return remote.New(ctx, config.Remote)
	}); e != nil {
		return e
	}
	startupCode = "service_start"
	nfsListener, e := net.Listen("tcp", fmt.Sprintf("127.0.0.1:%d", *nfsPort))
	if e != nil {
		return e
	}
	nfsConnections := &connections{Listener: nfsListener, active: map[net.Conn]bool{}}
	defer nfsConnections.Close()
	controlListener, e := net.Listen("tcp", fmt.Sprintf("127.0.0.1:%d", *controlPort))
	if e != nil {
		return e
	}
	defer controlListener.Close()
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	mux := http.NewServeMux()
	write := func(w http.ResponseWriter, status int, value any) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		json.NewEncoder(w).Encode(value)
	}
	guard := func(next http.HandlerFunc) http.HandlerFunc {
		return func(w http.ResponseWriter, r *http.Request) {
			supplied := r.Header.Get("Authorization")
			expected := "Bearer " + config.Token
			if subtle.ConstantTimeCompare([]byte(supplied), []byte(expected)) != 1 {
				write(w, http.StatusUnauthorized, map[string]string{"error": "unauthorized"})
				return
			}
			next(w, r)
		}
	}
	mux.HandleFunc("GET /v1/status", guard(func(w http.ResponseWriter, r *http.Request) {
		query := r.URL.Query()
		var status store.Status
		var e error
		if query.Get("desktop") == "1" {
			var folder *string
			if query.Has("folder") {
				path := query.Get("folder")
				folder = &path
			}
			status, e = s.DesktopStatus(folder, query.Get("transfers") == "1")
		} else {
			status, e = s.Status()
		}
		if e != nil {
			write(w, 500, map[string]string{"error": e.Error()})
			return
		}
		write(w, 200, status)
	}))
	mux.HandleFunc("POST /v1/watch", guard(statusWatchHandler(s)))
	mux.HandleFunc("GET /v1/trash", guard(func(w http.ResponseWriter, r *http.Request) {
		items, err := s.ListTrash()
		if err != nil {
			write(w, 500, map[string]string{"error": err.Error()})
			return
		}
		write(w, 200, map[string]any{"items": items})
	}))
	mux.HandleFunc("POST /v1/action", guard(actionHandler(s, cancel, write)))
	server := &http.Server{Handler: mux, ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 15 * time.Second, IdleTimeout: 30 * time.Second,
		BaseContext: func(net.Listener) context.Context { return ctx }}
	errorsC := make(chan error, 2)
	go func() { errorsC <- nfsserver.Serve(nfsConnections, s, s, config.ReadOnly, config.ExportName) }()
	go func() { errorsC <- server.Serve(controlListener) }()
	ready = true
	log.Printf("Harborleaf offline service v2 ready volume=%s", config.VolumeID)
	select {
	case <-ctx.Done():
	case e = <-errorsC:
		if e != nil && !errors.Is(e, net.ErrClosed) && !errors.Is(e, http.ErrServerClosed) {
			return e
		}
	}
	nfsConnections.Close()
	shutdown, cancelShutdown := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancelShutdown()
	server.Shutdown(shutdown)
	return s.Flush()
}

func (c configuration) validateSharedDirectoryRecovery() error {
	if c.Remote.Kind != "sftp" || c.Remote.Options["ssh"] == "" || c.Remote.SSHIdentity["hostname"] == "" || c.Remote.SSHIdentity["user"] == "" || c.Remote.SSHIdentity["port"] == "" {
		return store.ErrRebindInvalidState
	}
	return nil
}

func sharedDirectoryFailureCode(err error) string {
	switch {
	case errors.Is(err, store.ErrRebindPendingWrites):
		return "pending_writes"
	case errors.Is(err, store.ErrRebindMostlyMissing):
		return "mostly_missing"
	case errors.Is(err, store.ErrRebindContentMismatch), errors.Is(err, remote.ErrNotFound), errors.Is(err, remote.ErrConflict):
		return "content_mismatch"
	case errors.Is(err, store.ErrRebindInvalidState):
		return "invalid_state"
	case errors.Is(err, store.ErrRebindInsufficientCache):
		return "insufficient_cache"
	default:
		return "unavailable"
	}
}

// The Swift caller accepts at most 4 KiB of result JSON.
func truncateReportedPath(name string) string {
	const limit = 600
	if len(name) <= limit {
		return name
	}
	cut := len(name) - limit
	for cut < len(name) && !utf8.RuneStart(name[cut]) {
		cut++
	}
	return "…" + name[cut:]
}

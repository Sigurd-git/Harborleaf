package main

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"unicode"
	"unsafe"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
	"github.com/rclone/rclone/fs/config/obscure"
	"golang.org/x/sys/windows"
)

type profile struct {
	ID       string `json:"id"`
	Name     string `json:"name"`
	Protocol string `json:"protocol"`
	Address  string `json:"address"`
	Port     int    `json:"port"`
	Folder   string `json:"folder"`
	User     string `json:"user"`
	KeyFile  string `json:"keyFile"`
	Drive    string `json:"drive"`
	ReadOnly bool   `json:"readOnly"`
}

type savedProfile struct {
	profile
	Credential []byte `json:"credential,omitempty"`
}

type preferences struct {
	Profiles []savedProfile `json:"profiles"`
	Language string         `json:"language"`
	AI       aiSettings     `json:"ai"`
}

type aiSettings struct {
	Provider    string `json:"provider"`
	ClaudeModel string `json:"claudeModel"`
	CodexModel  string `json:"codexModel"`
}

func (s aiSettings) normalized() (aiSettings, error) {
	if s.Provider == "" {
		s.Provider = "codex"
	}
	if s.Provider != "codex" && s.Provider != "claude" {
		return s, uiError("invalid_ai_settings")
	}
	for _, model := range []*string{&s.ClaudeModel, &s.CodexModel} {
		*model = strings.TrimSpace(*model)
		if strings.HasPrefix(*model, "-") || strings.IndexFunc(*model, func(r rune) bool {
			return unicode.IsSpace(r) || unicode.IsControl(r)
		}) >= 0 {
			return s, uiError("invalid_ai_settings")
		}
	}
	return s, nil
}

func (s aiSettings) selectedModel() string {
	if s.Provider == "claude" {
		return s.ClaudeModel
	}
	return s.CodexModel
}

var profileID = regexp.MustCompile(`^[0-9a-f]{32}$`)

func newProfileID() string {
	var id [16]byte
	rand.Read(id[:])
	return hex.EncodeToString(id[:])
}

func readPreferences(root string) (preferences, error) {
	var result preferences
	data, err := os.ReadFile(filepath.Join(root, "connections.json"))
	if errors.Is(err, os.ErrNotExist) {
		return preferences{Language: "system", AI: aiSettings{Provider: "codex"}}, nil
	}
	if err != nil {
		return result, err
	}
	if err = json.Unmarshal(data, &result); err != nil {
		return result, err
	}
	if !validLanguage(result.Language) {
		return result, errors.New("invalid saved language")
	}
	if result.AI, err = result.AI.normalized(); err != nil {
		return result, err
	}
	ids := make(map[string]bool)
	for index, saved := range result.Profiles {
		if !profileID.MatchString(saved.ID) || ids[saved.ID] {
			return result, errors.New("invalid saved connection ID")
		}
		validated, err := normalizeProfile(saved.profile)
		if err != nil {
			return result, errors.New("invalid saved connection")
		}
		result.Profiles[index].profile = validated
		ids[saved.ID] = true
	}
	return result, nil
}

func writePreferences(root string, settings preferences) error {
	data, err := json.MarshalIndent(settings, "", "  ")
	if err != nil {
		return err
	}
	file, err := os.CreateTemp(root, "connections-*.tmp")
	if err != nil {
		return err
	}
	defer os.Remove(file.Name())
	_, err = file.Write(data)
	if err == nil {
		err = file.Sync()
	}
	if err = errors.Join(err, file.Close()); err != nil {
		return err
	}
	source, err := windows.UTF16PtrFromString(file.Name())
	if err != nil {
		return err
	}
	dest, err := windows.UTF16PtrFromString(filepath.Join(root, "connections.json"))
	if err != nil {
		return err
	}
	return windows.MoveFileEx(source, dest, windows.MOVEFILE_REPLACE_EXISTING|windows.MOVEFILE_WRITE_THROUGH)
}

func validLanguage(value string) bool { return value == "system" || value == "en" || value == "zh" }

func credential(data []byte, encrypt bool) ([]byte, error) {
	if len(data) == 0 {
		return nil, nil
	}
	input := windows.DataBlob{Size: uint32(len(data)), Data: &data[0]}
	var output windows.DataBlob
	var err error
	if encrypt {
		err = windows.CryptProtectData(&input, nil, nil, 0, nil, windows.CRYPTPROTECT_UI_FORBIDDEN, &output)
	} else {
		err = windows.CryptUnprotectData(&input, nil, nil, 0, nil, windows.CRYPTPROTECT_UI_FORBIDDEN, &output)
	}
	if err != nil {
		return nil, err
	}
	defer windows.LocalFree(windows.Handle(unsafe.Pointer(output.Data)))
	return append([]byte(nil), unsafe.Slice(output.Data, output.Size)...), nil
}

func normalizeProfile(p profile) (profile, error) {
	p.Name = strings.TrimSpace(p.Name)
	p.Address = strings.TrimSpace(p.Address)
	p.User = strings.TrimSpace(p.User)
	p.Folder = strings.TrimSpace(p.Folder)
	p.KeyFile = strings.TrimSpace(p.KeyFile)
	p.Drive = strings.ToUpper(p.Drive)
	if p.Name == "" || len(p.Name) > 160 || p.Address == "" || len(p.Address) > 2048 {
		return p, uiError("required")
	}
	if p.Drive != "" && (len(p.Drive) != 1 || p.Drive[0] < 'D' || p.Drive[0] > 'Z') {
		return p, uiError("drive_invalid")
	}
	if p.Port < 0 || p.Port > 65535 {
		return p, uiError("port_invalid")
	}
	if strings.ContainsAny(p.Folder, "\\\x00") ||
		strings.ContainsAny(p.User, "\r\n\x00") {
		return p, uiError("path_invalid")
	}
	for _, part := range strings.Split(p.Folder, "/") {
		if part == ".." || part == "." {
			return p, uiError("path_invalid")
		}
	}
	switch p.Protocol {
	case "webdav":
		address, err := url.Parse(p.Address)
		if err != nil || address.Hostname() == "" || address.User != nil || address.RawQuery != "" ||
			address.ForceQuery || address.Fragment != "" || (address.Scheme != "http" && address.Scheme != "https") {
			return p, uiError("webdav_url")
		}
		p.Port = 0
		p.KeyFile = ""
	case "sftp", "ftp", "ftps":
		p.Address = strings.TrimPrefix(strings.TrimSuffix(p.Address, "]"), "[")
		if strings.ContainsAny(p.Address, ":") && net.ParseIP(p.Address) == nil ||
			p.Address == "" || strings.ContainsAny(p.Address, "/\\@?# \t\r\n") {
			return p, uiError("host_invalid")
		}
		if p.Protocol != "sftp" {
			p.KeyFile = ""
		} else if p.KeyFile != "" && !filepath.IsAbs(p.KeyFile) {
			return p, uiError("key_path")
		}
	default:
		return p, uiError("protocol_invalid")
	}
	return p, nil
}

// Restrict edits of an existing connection to settings that cannot redirect its
// journal. A server, folder, protocol or account change needs a new connection.
func (p profile) target() string {
	data, _ := json.Marshal([]any{p.Protocol, p.Address, p.Port, p.Folder, p.User})
	return fmt.Sprintf("%x", sha256.Sum256(data))
}

func (p savedProfile) remoteConfig() (remote.Config, error) {
	config := remote.Config{Kind: p.Protocol, Root: p.Folder, Name: "harborleaf", Options: map[string]string{"user": p.User}}
	if p.Protocol == "webdav" {
		config.Options["url"] = p.Address
	} else {
		config.Options["host"] = p.Address
		if p.Port != 0 {
			config.Options["port"] = strconv.Itoa(p.Port)
		}
	}
	if p.Protocol == "ftps" {
		config.Kind = "ftp"
		config.Options["explicit_tls"] = "true"
	}
	if p.KeyFile != "" {
		config.Options["key_file"] = p.KeyFile
	}
	if len(p.Credential) != 0 {
		password, err := credential(p.Credential, false)
		if err != nil {
			return config, uiError("credential")
		}
		defer clear(password)
		secret, err := obscure.Obscure(string(password))
		if err != nil {
			return config, uiError("credential")
		}
		option := "pass"
		if p.Protocol == "sftp" && p.KeyFile != "" {
			option = "key_file_pass"
		}
		config.Options[option] = secret
	}
	return config, nil
}

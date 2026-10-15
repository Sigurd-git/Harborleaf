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
	"sync"
	"syscall"
	"time"

	"github.com/Sigurd-git/cloudmount/engine/internal/nfsserver"
	"github.com/Sigurd-git/cloudmount/engine/internal/remote"
	"github.com/Sigurd-git/cloudmount/engine/internal/store"
)

type configuration struct {
	Version             int           `json:"version"`
	VolumeID            string        `json:"volumeID"`
	Identity            string        `json:"identity"`
	StorePath           string        `json:"storePath"`
	MountPath           string        `json:"mountPath"`
	ExportName          string        `json:"exportName,omitempty"`
	Token               string        `json:"token"`
	ReadOnly            bool          `json:"readOnly"`
	CacheBytes          int64         `json:"cacheBytes"`
	MinFreeBytes        int64         `json:"minFreeBytes"`
	DirectoryTTLSeconds int           `json:"directoryTTLSeconds"`
	Transfers           int           `json:"transfers"`
	ReadAheadBytes      int64         `json:"readAheadBytes,omitempty"`
	Remote              remote.Config `json:"remote"`
}
type action struct {
	Action      string `json:"action"`
	Path        string `json:"path"`
	Source      string `json:"source"`
	OperationID string `json:"operationID"`
	Resolution  string `json:"resolution"`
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
		log.Printf("CloudMount 服务停止：%v", e)
		os.Exit(1)
	}
}
func run() error {
	nfsPort := flag.Int("nfs-port", 0, "loopback NFS port")
	controlPort := flag.Int("control-port", 0, "loopback control port")
	exportName := flag.String("export-name", "", "friendly NFS export alias (must match private configuration when both are set)")
	failpoint := flag.String("test-failpoint", "", "isolated test crash boundary")
	profilePath := flag.String("test-cpu-profile", "", "isolated benchmark CPU profile file")
	flag.Parse()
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
	if *nfsPort < 1 || *nfsPort > 65535 || *controlPort < 1 || *controlPort > 65535 || *nfsPort == *controlPort {
		return errors.New("invalid service ports")
	}
	var config configuration
	decoder := json.NewDecoder(io.LimitReader(os.Stdin, 1<<20))
	decoder.DisallowUnknownFields()
	if e := decoder.Decode(&config); e != nil {
		return fmt.Errorf("读取私有配置失败: %w", e)
	}
	if config.Version != 2 || len(config.Token) < 32 || config.Identity == "" || config.StorePath == "" {
		return errors.New("invalid service configuration")
	}
	if e := config.setExportName(*exportName); e != nil {
		return e
	}
	opts := store.Options{Path: config.StorePath, Volume: config.VolumeID, Identity: config.Identity, ReadOnly: config.ReadOnly, CacheBytes: config.CacheBytes, MinFreeBytes: config.MinFreeBytes, DirectoryTTL: time.Duration(config.DirectoryTTLSeconds) * time.Second, Transfers: config.Transfers, ReadAheadBytes: config.ReadAheadBytes}
	if *failpoint != "" {
		opts.Failpoint = func(boundary string) {
			if boundary == *failpoint {
				log.Printf("TEST crash boundary: %s", boundary)
				os.Exit(91)
			}
		}
	}
	s, e := store.Open(opts)
	if e != nil {
		return e
	}
	defer s.Close()
	if e = s.Start(func(ctx context.Context) (remote.Backend, error) { return remote.New(ctx, config.Remote) }); e != nil {
		return e
	}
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
		status, e := s.Status()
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
	log.Printf("CloudMount offline service v2 ready volume=%s", config.VolumeID)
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

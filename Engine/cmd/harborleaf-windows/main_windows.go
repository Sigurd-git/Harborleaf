package main

import (
	"crypto/rand"
	"embed"
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"mime"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"time"
	"unsafe"

	webview "github.com/jchv/go-webview2"
	"github.com/jchv/go-webview2/webviewloader"
	"golang.org/x/sys/windows"
)

//go:embed ui/*
var assets embed.FS

var version = "dev"

func main() {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	if err := run(); err != nil {
		dialog(0, "无法启动 Harborleaf。请确认已安装 Microsoft Edge WebView2 运行时。\n\n"+
			"Harborleaf could not start. Check that Microsoft Edge WebView2 Runtime is installed.\n\n"+err.Error())
	}
}

func run() error {
	if err := windows.SetDefaultDllDirectories(windows.LOAD_LIBRARY_SEARCH_DEFAULT_DIRS); err != nil {
		return err
	}
	local, err := windows.KnownFolderPath(windows.FOLDERID_LocalAppData, 0)
	if err != nil {
		return err
	}
	root := filepath.Join(local, "Harborleaf")
	if err := os.MkdirAll(root, 0700); err != nil {
		return err
	}
	lock, err := os.OpenFile(filepath.Join(root, "desktop.lock"), os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return err
	}
	defer lock.Close()
	var locked windows.Overlapped
	if err = windows.LockFileEx(windows.Handle(lock.Fd()), windows.LOCKFILE_EXCLUSIVE_LOCK|windows.LOCKFILE_FAIL_IMMEDIATELY, 0, 1, 0, &locked); err != nil {
		return errors.New("Harborleaf is already open. / Harborleaf 已在运行。")
	}
	settings, err := readPreferences(root)
	if err != nil {
		return err
	}
	installed, err := webviewloader.GetInstalledVersion()
	if err != nil {
		return err
	}
	if installed == "" {
		return errors.New("Microsoft Edge WebView2 Runtime")
	}

	app := &controller{root: root, preferences: settings, drives: make(map[string]*mount), failures: make(map[string]string)}
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return err
	}
	defer listener.Close()
	host := listener.Addr().String()
	session := rand.Text()
	server := &http.Server{
		Handler:           appHandler(app, host, session),
		ReadHeaderTimeout: 4 * time.Second,
		ReadTimeout:       10 * time.Second,
		WriteTimeout:      45 * time.Second,
		IdleTimeout:       30 * time.Second,
	}
	go server.Serve(listener)
	defer server.Close()

	window := webview.NewWithOptions(webview.WebViewOptions{
		DataPath: filepath.Join(root, "WebView2"), AutoFocus: true,
		WindowOptions: webview.WindowOptions{Title: "Harborleaf", Width: 1080, Height: 740, Center: true, IconId: 2},
	})
	if window == nil {
		return errors.New("unable to create the application window")
	}
	defer window.Destroy()
	app.mu.Lock()
	app.window = uintptr(window.Window())
	app.mu.Unlock()
	window.SetSize(760, 560, webview.HintMin)
	if err := installCloseGuard(uintptr(window.Window()), app); err != nil {
		return err
	}
	window.Navigate("http://" + host + "/" + session + "/")
	window.Run()
	return nil
}

func appHandler(app *controller, host, session string) http.Handler {
	ui, err := fs.Sub(assets, "ui")
	if err != nil {
		panic(err)
	}
	files := http.FileServerFS(ui)
	prefix := "/" + session + "/"
	origin := "http://" + host
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Host != host || !strings.HasPrefix(r.URL.Path, prefix) {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("Referrer-Policy", "no-referrer")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("Content-Security-Policy", "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'")
		mergeBody := r.URL.Path == prefix+"api/merge"
		if r.URL.Path != prefix+"api" && !mergeBody {
			if r.Method != http.MethodGet && r.Method != http.MethodHead {
				w.WriteHeader(http.StatusMethodNotAllowed)
				return
			}
			http.StripPrefix(strings.TrimSuffix(prefix, "/"), files).ServeHTTP(w, r)
			return
		}
		kind, _, _ := mime.ParseMediaType(r.Header.Get("Content-Type"))
		if r.Method != http.MethodPost || r.Header.Get("Origin") != origin ||
			(mergeBody && kind != "text/plain") || (!mergeBody && kind != "application/json") {
			w.WriteHeader(http.StatusForbidden)
			return
		}
		var query request
		if mergeBody {
			query.Action = "merge"
			query.ID = r.Header.Get("X-Harborleaf-Connection")
			query.OperationID = r.Header.Get("X-Harborleaf-Operation")
			query.Merge.ServerSHA256 = r.Header.Get("X-Harborleaf-Server-Hash")
			query.Merge.LocalSHA256 = r.Header.Get("X-Harborleaf-Local-Hash")
			if !profileID.MatchString(query.ID) || len(query.OperationID) < 12 ||
				len(query.Merge.ServerSHA256) != 64 || len(query.Merge.LocalSHA256) != 64 {
				http.Error(w, "invalid merge", http.StatusBadRequest)
				return
			}
			// Keep the metadata request limit for every other action. The reviewed
			// UTF-8 draft has its own same-origin endpoint and streams as plain text.
			control := http.NewResponseController(w)
			_ = control.SetReadDeadline(time.Time{})
			_ = control.SetWriteDeadline(time.Time{})
			query.Draft = r.Body
		} else {
			decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20))
			decoder.DisallowUnknownFields()
			if err := decoder.Decode(&query); err != nil || decoder.Decode(new(any)) != io.EOF {
				http.Error(w, "invalid request", http.StatusBadRequest)
				return
			}
		}
		if query.Action == "imageAdvice" {
			_ = http.NewResponseController(w).SetWriteDeadline(time.Now().Add(4 * time.Minute))
		}
		if query.Action == "review" || query.Action == "reviewImages" || query.Action == "textAdvice" || query.Action == "textDraft" || query.Action == "archive" {
			// Large comparisons can require multiple downloads or provider calls.
			// Each individual call handles its own timeout and request cancellation.
			_ = http.NewResponseController(w).SetWriteDeadline(time.Time{})
		}
		result, err := app.handle(r.Context(), query)
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		if err != nil {
			w.WriteHeader(http.StatusConflict)
			_ = json.NewEncoder(w).Encode(map[string]string{"error": mountError(err)})
			return
		}
		_ = json.NewEncoder(w).Encode(result)
	})
}

var (
	messageBox      = windows.NewLazySystemDLL("user32.dll").NewProc("MessageBoxW")
	userUILanguage  = windows.NewLazySystemDLL("kernel32.dll").NewProc("GetUserDefaultUILanguage")
	commonControls  = windows.NewLazySystemDLL("comctl32.dll")
	setSubclass     = commonControls.NewProc("SetWindowSubclass")
	defaultSubclass = commonControls.NewProc("DefSubclassProc")
)

func dialog(window uintptr, body string) {
	title, _ := windows.UTF16PtrFromString("Harborleaf")
	text, err := windows.UTF16PtrFromString(body)
	if err == nil {
		_, _, _ = messageBox.Call(window, uintptr(unsafe.Pointer(text)), uintptr(unsafe.Pointer(title)), 0x30)
	}
}

func installCloseGuard(window uintptr, app *controller) error {
	const wmClose = 0x0010
	cb := windows.NewCallback(func(hwnd, message, wparam, lparam, id, data uintptr) uintptr {
		if message == wmClose {
			language := "system"
			canClose := false
			if app.mu.TryLock() {
				app.reap()
				canClose = len(app.drives) == 0 && len(app.archiveWork) == 0
				language = app.preferences.Language
				app.mu.Unlock()
			}
			if !canClose {
				system, _, _ := userUILanguage.Call()
				if language == "zh" || language == "system" && system&0x3ff == 0x04 {
					dialog(hwnd, "请先断开所有盘符连接，或等待当前操作结束，再关闭 Harborleaf。")
				} else {
					dialog(hwnd, "Disconnect your drives or wait for the current operation before closing Harborleaf.")
				}
				return 0
			}
		}
		result, _, _ := defaultSubclass.Call(hwnd, message, wparam, lparam)
		return result
	})
	result, _, err := setSubclass.Call(window, cb, 1, 0)
	if result == 0 {
		return err
	}
	return nil
}

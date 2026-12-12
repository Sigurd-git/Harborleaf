package attachmentarchive

import (
	"context"
	"errors"
	"io/fs"
	"os"
	"path"
	"path/filepath"
)

const weChatBindingFile = "wechat-backup-target"

var (
	errWeChatBound   = errors.New("WeChat backup is bound to another archive target")
	errWeChatBusy    = errors.New("a WeChat backup or target change is in progress")
	errWeChatBinding = errors.New("the local WeChat backup target could not be read or saved")
)

// Keep the lock for the whole backup so a target change cannot overlap a write.
// Desktop state directories are attachment-archive/<connection ID>. Older
// callers can also supply a standalone archive state directory.
func bindWeChatArchive(ctx context.Context, stateDir, target string, switching bool) (func(), error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if !validArchiveHex(target, 64) {
		return nil, errArchiveRequest
	}
	shared := filepath.Dir(stateDir)
	perConnection := filepath.Base(shared) == "attachment-archive"
	if !perConnection {
		shared = stateDir
	}
	root, err := os.OpenRoot(shared)
	if err != nil {
		return nil, errors.Join(errWeChatBinding, err)
	}
	defer root.Close()
	lock, err := root.OpenFile(weChatBindingFile+".lock", os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return nil, errors.Join(errWeChatBinding, err)
	}
	release := func() { _ = lock.Close() }
	keep := false
	defer func() {
		if !keep {
			release()
		}
	}()
	if err := lockWeChatBinding(lock); err != nil {
		return nil, err
	}

	data, err := readLocal(root, weChatBindingFile, 65)
	bound := string(data)
	switch {
	case err == nil && !validArchiveHex(bound, 64):
		return nil, errWeChatBinding
	case err == nil && bound != target && !switching:
		return nil, errWeChatBound
	case errors.Is(err, fs.ErrNotExist) && !switching:
		if err := checkLegacyWeChatTarget(ctx, root, target, perConnection); err != nil {
			return nil, err
		}
	case err != nil && !errors.Is(err, fs.ErrNotExist):
		return nil, errors.Join(errWeChatBinding, err)
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if bound != target {
		if err := saveLocal(root, weChatBindingFile, []byte(target), true); err != nil {
			return nil, errors.Join(errWeChatBinding, err)
		}
	}
	keep = true
	return release, nil
}

// Older versions stored manifests per connection and target. A local WeChat
// record at any other target requires an explicit choice before upgrading the
// backup destination. Old manifests have no local-versus-recovered flag.
func checkLegacyWeChatTarget(ctx context.Context, root *os.Root, target string, perConnection bool) error {
	if !perConnection {
		return checkLegacyWeChatConnection(ctx, root, ".", target)
	}
	profiles, err := fs.ReadDir(root.FS(), ".")
	if err != nil {
		return errors.Join(errWeChatBinding, err)
	}
	for _, profile := range profiles {
		if profile.IsDir() {
			if err := checkLegacyWeChatConnection(ctx, root, profile.Name(), target); err != nil {
				return err
			}
		}
	}
	return nil
}

func checkLegacyWeChatConnection(ctx context.Context, root *os.Root, profile, target string) error {
	targets, err := fs.ReadDir(root.FS(), profile)
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		return errors.Join(errWeChatBinding, err)
	}
	for _, old := range targets {
		if !old.IsDir() || old.Name() == target || !validArchiveHex(old.Name(), 64) {
			continue
		}
		directory := path.Join(profile, old.Name(), "records")
		files, err := fs.ReadDir(root.FS(), directory)
		if errors.Is(err, fs.ErrNotExist) {
			continue
		}
		if err != nil {
			return errors.Join(errWeChatBinding, err)
		}
		for _, file := range files {
			if err := ctx.Err(); err != nil {
				return err
			}
			manifest, ok := parseManifestFile(file.Name())
			if !ok || manifest.compressedCodex || !file.Type().IsRegular() {
				continue
			}
			data, err := readLocal(root, path.Join(directory, file.Name()), archiveManifestLimit)
			if badLocalManifest(err) {
				continue
			}
			if err != nil {
				return errors.Join(errWeChatBinding, err)
			}
			if row, err := readManifestRecord(data, old.Name(), manifest); err == nil && row.Source == "wechat" {
				return errWeChatBound
			}
		}
	}
	return nil
}

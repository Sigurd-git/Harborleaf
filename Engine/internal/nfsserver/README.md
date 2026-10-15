# Offline NFS handler

`New(fs billy.Filesystem, identity IdentityFS, readOnly bool) *Handler` creates
one export. `Serve(listener net.Listener, fs billy.Filesystem, identity IdentityFS,
readOnly bool) error` runs go-nfs on the caller's listener. The main program should
bind `127.0.0.1:0`; this package does not create a mount or access an OS volume.
Both interfaces must describe the same virtual filesystem. Identity paths are
absolute POSIX paths within that filesystem, with `/` as root.

Handles are exactly 24 bytes: the 16-byte persistent volume ID followed by the
8-byte big-endian persistent node ID. `PathForID` resolves the current path on
every request. The store must preserve IDs across content changes and renames,
never reuse a deleted ID, and return not-exist for deleted IDs. There is no
path-to-handle cache or content-generation component. `ToHandle` has no error
return in go-nfs; an identity/path error produces an empty handle, subsequently
rejected as ESTALE.

## go-nfs v0.0.4 compatibility constraints

Verified against the installed v0.0.4 source and the repository's
`docs/evidence/rclone-nfs-handler.go`:

1. **File IDs:** `file.GetInfo` accepts `file.FileInfo`, `*file.FileInfo`, or on
   Unix `*syscall.Stat_t`. Otherwise `ToFileAttribute` hashes the path. The adapter
   supplies `file.FileInfo.Fileid = NodeID` for `Stat`, `Lstat`, and every
   `ReadDir` entry, retaining recognized ownership/link/device metadata.
2. **Directory cookies:** go-nfs sorts entries by their exact `Name()` and uses
   indices plus 2 as cookies (`.`/`..` have 0/1). Its READDIR count must be at
   least 1024; `HandleLimit()/2` also limits a page. This handler returns a large
   positive limit. A listing must not contain `.` or `..` entries or names with
   `/` or NUL. Unicode and case are retained.
3. **Cookie verification:** the optional `nfs.CachingHandler` implementation
   computes a verifier from the volume ID, directory ID and sorted entry
   names/IDs. Filesystems exposing `CachedDirectoryRevision` can reuse one
   prepared listing (at most 16,384 entries) after checking its current token
   on every RPC. Store reconciles pending SQLite updates before supplying that
   token; mutations discard prepared attributes as well as namespace entries.
   Other filesystems always reload. Changed names/IDs produce BAD_COOKIE on
   continuation, including same-name replacement. Directory rename alone does
   not change the verifier.
4. **Rename/remove:** both RPC implementations call `InvalidateHandle` after
   the filesystem mutation. This handler validates length/volume without
   deleting identity information. Deletion is detected by `PathForID`; malformed,
   foreign-volume, deleted and unresolved handles return `NFSStatusStale`.
5. **Write durability:** upstream WRITE uses `OpenFile(O_RDWR)`, optional `Seek`,
   `Write`, and `Close`, then reports FILE_SYNC for all accepted stability modes.
   COMMIT performs no flush. The store must finish SQLite FULL durable data and
   metadata persistence before `Write` returns; SETATTR's `Truncate` and other
   mutation operations need their own durable store semantics. Upstream does not
   reliably close the opened file on a Seek/Write error, so failure cleanup must
   not depend solely on a later Close.
6. **Read-only:** upstream mutating RPCs and ACCESS consult WriteCapability.
   The adapter additionally rejects mutation methods and writable opens, guards
   Write/Truncate on read-only files, clears write/truncate capabilities, and
   returns nil from Change. Upstream read-only COMMIT returns SERVERFAULT rather
   than ROFS; the handler API cannot override that response.
7. **Attributes and unsupported operations:** Change exposes a guarded
   `billy.Change` only when the writable underlying store implements it.
   SETATTR size uses OpenFile/Truncate/Close separately. Hard links and special
   files require `nfs.UnixChange`, which this adapter does not expose. Upstream
   FSINFO nevertheless advertises link/symlink support based on billy.Symlink.
8. **Mount/auth/lifecycle:** only the exact mount path `/` is accepted. AUTH_UNIX
   and AUTH_NULL are advertised and accepted, but upstream ignores UID/GID
   credentials. The caller must retain the loopback listener boundary. Closing
   the listener stops Serve, returning the Accept error; existing connections
   need caller-managed shutdown. No per-user authorization is provided.
9. **Filesystem metadata and confinement:** FSStat byte totals/free/available
   come from Usage; inode counts cannot be obtained from that interface and
   remain zero. Upstream fattr FSID remains zero and atime/ctime come from
   ModTime. Lexical root traversal is rejected before Join can clean it away;
   the supplied store must also keep symlink resolution inside its virtual
   root. This adapter is not a sandbox for an arbitrary host filesystem.

## Verification

Tests use memfs and fake persistent identity metadata, including a simulated
identity/handler reopen. A TCP RPC test runs only on a random loopback port and
checks both auth flavors, on-wire ESTALE, read-only WRITE, successful FILE_SYNC,
multi-page READDIR and BAD_COOKIE after mutation. A stable 4096-entry directory
test covers READDIR and READDIRPLUS with 8192/32768-byte budgets, reversed backend
ordering, page retransmission, EOF, inode IDs, and a handler restart halfway
through READDIRPLUS. Both generic fresh listings and revision-checked prepared
listings return all 4096 names exactly once. Prepared traversal performs one
backend listing, or two across a handler restart, for 68/276 RPCs. Store tests
cover unrelated updates, cross-parent moves, cached identity eviction,
rollback, same-name recreation and unsynced attribute invalidation. Directory
metadata extraction is deferred to entries emitted in the current page. This
does not verify SQLite
durability or a Darwin kernel mount; those belong to the store and main program.

Run from Engine: `go test ./internal/nfsserver`. If the supplied go.sum contains
only `/go.mod` checksums, ordinary readonly testing cannot compile imported
packages. For isolated verification without editing the repository's module
files, copy go.mod/go.sum to temporary `.verification.mod`/`.verification.sum`
inside this directory and set
`GOFLAGS='-modfile=internal/nfsserver/.verification.mod -mod=mod'` for the test.
Delete these temporary files after verification.

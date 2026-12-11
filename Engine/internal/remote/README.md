# Remote adapter contracts

Only paths relative to Config.Root are accepted by operations. Root itself may
be relative or absolute and contain spaces or Unicode. Credentials and options
are never included in adapter error messages.

## Upload journal integration

Pass the immutable journal ID on every initial upload and retry:

```go
ctx = remote.WithOperationID(ctx, operation.ID)
version, err := backend.Put(ctx, operation.Path, snapshot, operation.Size, &operation.Base)
```

IDs must be globally unique, 1..128 ASCII letters/digits/`-`/`_`, and retain the
same content and destination throughout an operation. Same-parent files named
`.harborleaf-upload-<id>-<path digest>.tmp` belong exclusively to that operation.

FTP/SFTP always upload to this sibling; callers without an ID get a random UUID.
Rechecks before rename preserve changed destinations. Retrying overwrites only
the owned temporary file in full, rather than trusting an orphan's size. An EOF
from commit may mean success: the Store verify phase must check final bytes/hash
before retrying. No destination is removed as error cleanup, and no backup of
the existing remote content is stored.

FTP uses rclone's Move/RNFR/RNTO. SFTP uses the configured native SSH authentication
or existing external SSH command for a lazy pool of POSIX-only commit sessions.
The pool has at most eight persistent clients, independent of the file count.
Native password, private key, certificate and agent settings retain
known-hosts/pinned-key validation. Its actual negotiated connection must advertise
`posix-rename@openssh.com`; the final baseline is rechecked after connection setup.
Rclone 1.75.2's fallback Remove+Rename is never used for upload commit. Native SSH
supports `server_command`/`set_env`; external SSH with these extra settings, native
SOCKS/HTTP proxy settings, or a missing POSIX extension return ErrUnsupported
instead of risking the original or bypassing the configured endpoint. Agent/PATH/host-key policy and
`-F`/`-S`/alias are inherited; no ControlMaster override or master shutdown occurs.

Every commit checks destination metadata on its exclusively leased client before
rename. Relative roots resolve once per client. Successful calls detach the
caller's deadline; healthy clients remain reusable after logical conflicts.
Network/unknown errors or cancellation during a call
discard a client; a later operation reconnects without replaying an ambiguous
rename. Backend.Close closes pooled transports/subsystem processes, including
busy clients, plus rclone's own resources. An existing OpenSSH master is retained.
Native clients use up to eight separate transports; external clients reuse a
configured master. The server's session limit must accommodate these clients
and rclone's upload sessions on that master.

WebDAV stages uploads when WithOperationID is supplied. Existing strong versions
use MOVE with a destination-tagged DAV `If` header after a read-only bad-tag probe
has returned 412. The source's If-Match alone does not protect the destination.
Creation uses Overwrite:F. If tagged conditions are ignored, ordinary commit is
allowed only with `allow_unconditional_writes=true`, with Conditional()==false.
Some servers, including Cloudreve 4, ignore Overwrite:T and answer 405 when MOVE
targets an existing file. The adapter then rechecks the destination, PUTs the
staged bytes directly onto it and removes the temporary. Later replacements on
that connection PUT directly after the usual preflight, keeping the same
check-to-commit window as ordinary unconditional commits.
Weak/missing versions remain metadata checks. Legacy WebDAV Put without an ID
still streams directly to the destination and can leave a partial file if the
server commits incoming bytes before a connection failure.

Temporary siblings are hidden from List, but unfinished/conflicting uploads
block directory deletion: DAV directory removal lists include them, and FTP/SFTP
only Rmdir. Resolve/cancel/clean up the upload before removing its parent. Reserved
directories `.harborleaf-delete-<id>` likewise belong to DirectoryDeleter; it
requires a stable persisted expected version and ID on response-loss recovery.

FTP/SFTP rename, weak DAV versions, and explicitly ordinary DAV commits still
have a preflight-to-commit CAS window. POSIX rename avoids deleting the original
on a failed rename, but does not provide metadata CAS or no-overwrite creation.
HTTP read-only capability evidence is endpoint-specific, not a guarantee about
all methods on an inconsistent server. Collection ETags need not cover children.

Ordinary SFTP file namespace moves use a leased client's standard RENAME after
checking the source baseline and absent destination. They never use rclone's
overwriting Move or its Remove+Rename fallback. A destination already occupied
by another client returns ErrConflict; successful moves keep the existing SSH
master alive. Upload replacement continues to use the separate POSIX commit.

## Versions and bounded streaming

SFTP negotiates the advertised OpenSSH limits extension on each authenticated
data session. It uses up to 255 KiB packets within both peer limits and the
pinned client's receive limit, with at most 4 MiB of outstanding payload per
file. Unknown servers keep 32 KiB packets. All bytes of a continuous download
still use one remote handle. A reader exclusively holds its pooled data client
until Close. The optional ReadVerifier checks the current pathname on that same
lease, avoiding another handshake for each stream's first version check. It uses
STAT rather than old-handle FSTAT, so replacement or deletion is visible. Other
independent metadata can require another client. Cancellation closes
only this client's transport or external subsystem child, preserving any existing
OpenSSH master and other readers. Healthy full/range reads return the client to
the pool only after the cancellation callback is detached and joined. Finite
reads replenish a bounded ring of individual packets and stop at their requested
length even when the remote file grows. The store
commits an initial 1 MiB prefix for interactive reads
before continuing at 16 MiB boundaries, retaining fsync and version checks.

DAV header/XML ETags normalize to canonical quotes, preserving weak markers and
opaque tokens. Successful PUT returns full Stat metadata; response ETag/size
contradictions are conflicts. This extra metadata request prevents incomplete
mtime baselines, but cannot prove ownership without a server version marker.
Persisted legacy baselines are not rewritten by the adapter.

VersionedReader performs one conditional GET after capability verification,
without per-file probes or Stat. ErrUnsupported uses the caller's old
Stat/Open/Stat path; ErrConflict must not silently retry as an ordinary download.
Read/close the returned stream and verify completion before marking it cached.

HTTP Client's default total timeout is zero. Dial, TLS handshake, and response
header timeouts remain bounded. Caller ctx controls streaming. An explicit
legacy `timeout` option applies only when the caller has no deadline, so it cannot
shorten the sync/download/metadata caller's selected deadline.

## Adapter integration regression

`go test -mod=readonly ./internal/remote` includes authenticated loopback SSH
regressions using the real rclone constructor, absolute/relative/empty roots,
staged creation/replacement, failed-stream preservation, changed host keys and
the final commit preflight. To additionally launch the harness's Python FTP/SFTP
servers on fresh TempDir roots and ephemeral ports:

```sh
HARBORLEAF_REAL_FIXTURE=1 go test -mod=readonly ./internal/remote -run TestRealProtocolFixtureStagedUploads -count=1 -v
```

Set `HARBORLEAF_UV` to the uv executable if it is absent from PATH. This check also
verifies an 8 MiB upload, range reads, eight parallel uploads, and nonempty Rmdir.
It rebuilds the adapter from current source; it does not replace application
binaries or rerun the Store/NFS harness.

The default suite also performs 4096 simulated staged commits with eight
concurrent leases against authenticated loopback SSH. Native setup is bounded
to eight authentications/SFTP clients; external `/usr/bin/ssh` uses eight clients
over one test-owned existing master and one authentication. Shutdown checks
assert that owned sessions close while that master remains alive. These are
connection-reuse regressions, not Store/NFS throughput benchmark results.

The version-qualified module replacement uses the checked-in rclone v1.75.2
source copy in `Engine/third_party/rclone`. Its external SSH session publishes
exit completion through `atomic.Bool` after `Cmd.Wait` returns; reuse checks no
longer read `exec.Cmd.ProcessState`. The former race skip has been removed.
External rclone shutdown, real `/usr/bin/ssh` subsystem loss/reconnect and all
4096-commit pool cases run under `-race`, retaining the existing test-owned SSH
master. Patch provenance, exact changes and checks are documented in
[PATCHES.md](../../third_party/rclone/PATCHES.md). The original failing stacks
remain in [.validation/rclone-external-race.md](.validation/rclone-external-race.md)
as historical evidence.

## Explicit FTPS TLS regression

```sh
go test -mod=readonly ./internal/remote -run TestExplicitFTPS -count=1 -v
```

The real Go loopback FTP server upgrades its control socket using AUTH TLS,
requires PROT P, and performs TLS handshakes on passive STOR/RETR/MLSD sockets.
Tests construct the pinned rclone backend, create/overwrite a staged file,
download a range, list and delete it. Private fixture CA trust and localhost
hostname validation apply to both control and data connections. Unknown CA,
wrong hostname and expired certificates are rejected on each channel; rejected
downloads return no bytes and rejected upload TLS preserves an existing
destination. No InsecureSkipVerify, system CA
change, user configuration change or modification to the integration fixture
scripts is used.

Rclone FTP obtains its TLS config through fshttp.NewTransport's process-wide
singleton, initialized by the first caller. Each certificate scenario therefore
runs in a separate test subprocess with its own context-only CaCert setting.
Its test CA cannot contaminate other tests/backends. This verifies explicit FTPS
with normal certificate checks; it does not assert support for different
per-remote custom CA policies within the same rclone process, implicit FTPS, or
servers requiring TLS data-session resumption.

## SFTP factory cancellation

The local SFTP patch makes native dialing/handshake, external process startup,
SFTP VERSION and constructor root metadata honor caller cancellation. Joined
callbacks close only resources owned by the initializing client, stop retries
after cancellation and detach on success. The ready pooled connection survives
canceling the factory context. For external multiplex clients, input is closed
before killing/reaping the owned child so an otherwise idle subsystem does not
remain on the master; master configuration/lifetime is untouched.

Default strict regressions exercise cancel/deadline during stalled banner,
VERSION and root initialization, absence of a surviving owned SSH child, channel
cleanup with the master alive, and successful later reads/writes after factory
context cancellation. These are constructor lifetime guarantees, not a claim
that every upstream API or authentication-agent implementation is cancellable.
Existing pacer/token waits are unchanged. The old dependency-only diagnostic in
[.validation/sftp-factory-cancel.md](.validation/sftp-factory-cancel.md) is retained
as historical evidence; current validation is in
[.validation/local-rclone-patch.md](.validation/local-rclone-patch.md).

## External SSH target identity

`Config.SSHIdentity` / JSON `sshIdentity` accepts the original, unpinned `ssh -G`
map supplied by Swift: `hostname`, `user`, `port`, `identityfile`, `proxyjump`,
`controlpath`, `proxycommand`, `identityagent`, `certificatefile`. Repeated file
values are joined with newlines; absent optional fields can be omitted. The
adapter snapshots this map without mutating the caller. A missing map snapshots
the first resolution for the current backend; persistent service callers should
always supply the original map for construction/reconnect checks.

Construction, every external mutation and every new safe-committer connection
resolve the original command with `ssh -G` (no SSH network connection). Changed
fields or invalid configuration return `ErrIdentityChanged`, retaining a sticky
block on that backend. Cancellation/deadline errors remain distinguishable.
Output/stderr/config values are never copied into error messages. Each probe
has an eight-second limit and output is capped at one MiB.

Only overlapping probes share an in-flight observation. Completed observations
are never cached: each subsequent mutation/final commit starts a fresh check.
A canceled waiter cannot cancel another caller's healthy probe.

Actual rclone lazy connections and safe committers receive original effective
HostName/User/Port/ControlPath via argv, retaining the alias and -F/Include for
other behavior. Already-expanded literal percent signs in ControlPath are
escaped before OpenSSH parses it again. No ControlMaster override, master
control operation, shared-master close or forwarding change is issued. Target
pinning protects a configuration change between the check and process spawn.

Store handles the sentinel by atomically persisting identity_blocked/paused and
an available original backend identity fingerprint, keeping the queue and
snapshots. Restart does not automatically reconnect/replay a blocked journal.
Explicit resume must reconstruct the original identity, match the retained
fingerprint when available and verify the root before clearing both durable
barriers. Its network/Close calls occur outside the Store mutex; newer failures
or pause requests invalidate an older resume result. Status preserves the clear
identity-blocked reason even when later unrelated errors occur.

Tests and current results: [.validation/ssh-identity.md](.validation/ssh-identity.md).


## WebDAV adaptive request admission and incremental directories (0.2.6)

One backend-wide gate initially admits eight HTTP streams and grows under real
load to at most 32. A stream holds its slot through the response body, including
HTTP/2 multiplexing. HTTP 429/503 halves the limit and publishes one shared
Retry-After cooldown. Safe reads can retry within their bounded policy; mutations
are never automatically replayed by the HTTP layer. Store dispatch reads the
throttle epoch even when an intermediate read retry recovers. Request counters
measure actual attempts, not logical file operations, without paths or secrets.

`DirectorySyncer.SyncDirectory` returns a complete initial child list or an RFC
6578 changed/deleted delta and replacement token. REPORT is scoped to one exact
collection and performs capability discovery without an extra OPTIONS probe.
An explicit unsupported-report response falls back to List for that collection.
When REPORT returns HTTP 404, a depth-zero PROPFIND must confirm the target is
a collection before the backend switches to List. Authentication and permission
errors propagate, and an invalid sync token requires a new full baseline.
Parsing validates token syntax, collection boundaries, percent-encoded
Unicode paths, duplicates, status/property completeness, upload temporaries and
bounded XML depth/entry/body size before returning any delta. Store commits the
namespace and token together and refuses token advancement across protected
local changes. The complete refresh path is separately tested against the
ordinary List fallback; arbitrary WebDAV servers are not assumed to support
RFC 6578.

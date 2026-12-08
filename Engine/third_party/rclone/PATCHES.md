# Harborleaf's local rclone v1.75.2 patches

## Provenance and dependency selection

This directory is a complete copy of the Go module-cache source for
`github.com/rclone/rclone@v1.75.2` (approximately 47 MiB), copied into the project
on 2026-10-14. The original module cache and global Go configuration were not
modified. The upstream LICENSE and original module go.mod/go.sum are retained.

- Source: https://github.com/rclone/rclone
- Exact tag: `refs/tags/v1.75.2`
- Source commit: `be8d6044eacb843b74d335db0c5fbe09222031fe`
- Version timestamp: `2026-10-09T09:34:46Z`
- Module sum: `h1:0cqa6P3WmhGnu2NeOdZSetJnacpwCRtpsNbHOICqPk8=`
- Upstream go.mod sum: `h1:YmKNkhnFIoIwLsEZl7FSN756Iq5ZXy3LPDuypnuFocA=`

Engine/go.mod keeps the v1.75.2 requirement and selects only this exact version
with `replace github.com/rclone/rclone v1.75.2 => ./third_party/rclone`.
Engine/go.sum retains its original entries and bytes (SHA-256
`8306c0d4aeec7efa17938cc366727a5eeb22788153277ba3a238be4457238727`).
A local replacement is verified against the pinned source by reviewing the local
diff. The dependency versions and public Backend interface retain their upstream
definitions.

## Local source changes

The following modifications apply to `backend/sftp`:

1. `ssh_external.go`: replace the unsynchronized read of Cmd.ProcessState in
   exited() with an atomic.Bool load. Wait publishes true only after Cmd.Wait
   finishes, while the existing sync.Once still protects the wait result.
   This fixes the observed background Wait versus CanReuse race during actual
   rclone uploads/shutdown; serializing wrapper calls cannot order that waiter.
2. `ssh_external.go`: the private process context observes the caller only
   during initialization. Context cancellation closes the owned stdin before
   killing the owned child, and Close waits for it. Closing stdin first is
   necessary for an idle multiplexed SFTP subsystem to receive EOF rather than
   linger on an existing master. There are no master control commands, signals
   to the master, ControlMaster changes or shared-resource closes.
3. `ssh_internal.go`: a local dialer passes caller ctx to native TCP dialing,
   including existing proxy helpers. A joined callback closes that owned socket
   during proxy negotiation/SSH handshake, then detaches after success.
4. `initialization.go` (new): a repeatable stop-and-join helper for cancellation
   callbacks. Successful resources outlive their construction ctx; a canceled
   synchronous constructor returns only after cleanup, without abandoning a
   worker goroutine that still owns a connection or SSH child.
5. `sftp.go`: pass ctx through connection construction, cover SFTP VERSION and
   initial root metadata with the owned-resource callbacks, reject canceled
   connection retries and clean the failed new Fs pool/timer. Preserve the
   existing successful and ErrorIsFile constructor behavior.
6. `ssh_external_atomic_test.go` (new): simultaneous exit polling and Wait for
   success, nonzero exit and cancellation, including preserved wait status and
   repeated Wait/Close. A private child test process avoids shell assumptions.
7. `ssh_external.go`, `sftp.go`: keep a mutex-protected 16 KiB stderr tail for
   each external SSH process. A failed SFTP handshake waits for actual child
   exit and the joined stderr copier before reading diagnostics. If stdout
   closes but the process stays alive, a one-second grace period cancels and
   reaps only that owned client; the initialization context can cancel sooner.
   Only actual SSH exit status 255 plus an observed host-key-verification or
   public-key/authentication permission-denied diagnostic produces a fixed,
   sanitized error. Raw stderr, usernames, hostnames and paths are not included.
   Successful exit, another exit status, plain EOF and cancellation never imply
   either classification. Explicit SetStderr writers retain their existing
   output contract. Existing master ownership/control semantics are unchanged.
8. `ssh_external_diagnostic_test.go` (new): an owned test-binary child closes
   stdout before emitting delayed/split stderr, emits more than the capture
   bound, or exits with unknown/success/non-SSH status. Tests check actual exit
   before initialization returns, sanitized errors, prompt cancellation and
   concurrent bounded writes/reads. Engine/internal/remote additionally checks
   real /usr/bin/ssh rejection of isolated wrong host/client keys, a successful
   connection control, and preservation of only the observed error classes.

Engine/internal/remote/remote.go preserves these two explicit rclone errors
through the existing sanitized remoteError formatter. It does not infer an
authentication failure from EOF, network errors, deadlines or arbitrary text.

Factory cancellation tests live in Engine/internal/remote and exercise the real
locally replaced rclone constructor: native and real /usr/bin/ssh, stalled
banner/VERSION/root metadata, explicit cancel and deadlines, no retry after
cancel, no surviving owned process/channel, existing-master survival, and no
closure/reconnection of the ready client after factory ctx cancellation.
Real subsystem disconnect/reconnect and shutdown are also checked under -race.
The old external-rclone race exception and its build-tag helper files were
removed; this is a source fix rather than a suppressed test.

## Validation and boundaries

Harborleaf 0.2.2 adds `sftp_limits.go` and tests. At session initialization it
queries `limits@openssh.com` only when VERSION advertises version 1. Packet
payloads are bounded by the server's read/write/packet limits and pkg/sftp's
256 KiB receive ceiling, leaving 1 KiB framing headroom (maximum 255 KiB).
The concurrent request window stays at or below 4 MiB per file. Servers without
the extension, or explicitly returning OP_UNSUPPORTED, retain the 32 KiB
fallback; explicit packet overrides are preserved. This reduces request counts
without adding SSH sessions or combining bytes from multiple file handles.
The read-only INIT/VERSION/limits exchange completes before pkg/sftp's dispatcher
starts; the captured VERSION is replayed and its identical INIT is consumed.
Malformed replies fail closed and existing constructor cancellation owns cleanup.
Nonpositive packet/concurrency values fail before the handshake; VERSION retains
the pinned client's 256 KiB bound, including large valid unknown extensions.

The 0.2.2 reader now holds its pooled connection exclusively through Close.
Its context can abort a stalled download by closing the underlying transport
before the SFTP receive loop; external SSH closes only its owned subsystem child,
never an existing master. Close is idempotent, joins the pump and callback, and
returns a healthy connection only after cancellation can no longer reach it.
Finite reads use bounded pipelined chunks rather than scheduling bytes beyond
their range; completion is published before EOF. Normal full/range reads retain
connection reuse, including metadata captured before the remote file grows.
The client records its negotiated packet size and request count; a bounded ring
issues one ReadAt per packet on the same handle and replenishes each slot after
ordered delivery. A slow packet does not impose a barrier on an entire window.
The error path closes the owned transport and joins every in-flight ReadAt before
releasing the file. Disabling concurrent reads reduces the ring to one slot.
The read closer exposes StatPath on that lease to validate the current pathname,
including replacement or deletion. It uses STAT, not FSTAT, and shares Open's
cancellation scope; Close joins these checks before returning the connection.
The finite pump enforces the range itself, without a second LimitedReadCloser
whose mutable byte counter races concurrent Read and Close. Pump failures close
the writer end with their original error; premature EOF becomes UnexpectedEOF.
Unrelated metadata operations may use another client while the reader owns its lease.
Real native/external-master tests cover stalled reads, context deadlines, early
Close, another reader surviving, Store.Close, durable prefix recovery after
restart, range reuse, remote growth, and connection-token accounting.


Run from Engine with Go 1.26.0, without modifying dependency metadata:

```sh
go test -mod=readonly -race github.com/rclone/rclone/backend/sftp \
  -run '^TestSSHExternal(AtomicExit|WaitMultipleCalls|CloseMultipleCalls)' -count=3 -v
go test -mod=readonly -race ./internal/remote -count=1 -v
```

The private upstream race targets passed three repetitions in 1.685 s; the
complete remote race suite passed in 17.893 s and the ordinary remote suite in
8.262 s. External rclone shutdown/exit cases ran without the former race skip.
Full results and logs: [remote validation](../../internal/remote/.validation/local-rclone-patch.md).
Tests create only owned loopback fixtures and temporary trust/configuration;
they do not use production mounts or global CA/user SSH configuration. The main
Engine/bin binary is deliberately left for the caller's final build.

The external-SSH diagnostic extension was additionally validated with:

```sh
go test -mod=readonly -race github.com/rclone/rclone/backend/sftp \
  -run '^TestSSHExternal(InitializationDiagnostic|DiagnosticCancellation|StderrBoundAndConcurrentAccess|AtomicExit|WaitMultipleCalls|CloseMultipleCalls)' \
  -count=3 -timeout=60s -v
go test -mod=readonly -race ./internal/remote -count=1 -timeout=180s -v
```

These runs passed in 2.881 s and 18.492 s respectively. The remote run included
actual /usr/bin/ssh wrong-host-key and wrong-client-key rejection plus a valid
connection control, as well as the existing cancellation and master-survival
tests. The optional Python real-protocol fixture test remained skipped without
HARBORLEAF_REAL_FIXTURE=1. A rebuilt service and the full mounted SSH validation
matrix remain separate caller acceptance steps; these results do not assert
that those end-to-end checks have run.

The cancellation fix covers owned network/process initialization. It does not
rewrite upstream authentication-agent implementations, pacer/token waiting or
all already-established operation cancellation. FTP/SFTP metadata preflight
and POSIX rename still have their documented server-side CAS limits; this patch
does not change commit/conflict semantics or rclone's protocol scope.

## FTPS archive uploads

On archive connections with explicit TLS, `backend/ftp` sends `close_notify`
on a written data socket and waits up to one second for the peer to close
before closing TCP. Unread TLS data can otherwise cause a TCP reset while an
upload is still being received. Archive publication requires a successful STOR
and SHA-256 verification of the complete staged file. Harborleaf enables this
behavior only for archive transfers.

Five archive, index rebuild, and restore runs each passed against vsftpd 3.0.5
with TLS session reuse required and against pyftpdlib with PyOpenSSL. Each run
verified a 2,098,752-byte file and used a trusted fixture certificate.

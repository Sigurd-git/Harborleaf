# CloudMount connector for Sheru

This connector exposes a Sheru filesystem root with active CloudMount mounts as child directories. Ordinary browsing, file reads, creation, rename, move, copy, duplicate, and upload use the local mounted directory. Pin, unpin, evict, sync, permanent deletion, status, and historical trash listing/restore use CloudMount's `cloudmountctl` JSON interface. The connector does not read profiles or credentials.

## Sheru compatibility

The manifest follows Sheru 0.1.17's packaged `fs-provider` shape: `runtime.type: sheru-ts`, `services.fs`, and `execTools`. Version 0.2.5 disables `services.nodes.enumerate`: Sheru preserves the singleton root's filesystem capability, so its one sidebar entry opens a connection list. UUID-prefixed paths identify each mount; old `deviceId` locations remain supported without advertising additional sidebar nodes. The manifest sets `canDelete: true` and `canUndo: false`; only `fs.delete` requests permanent deletion, after confirmation. There is no `fs.trash` handler.

Unmodified Sheru 0.1.17 does not consume the connector's `commands.list` in its native context menu. Its native **Move to Trash** uses Foundation and is disabled for provider children; its theme uses `fs.delete` and a non-undoable confirmation. CloudMount adds a separately built local compatibility bridge for the verified arm64 Sheru 0.1.17 executable. This bridge appends **使离线可用**, **仅在线**, **释放本地空间**, and **永久删除** directly to native list and icon context menus, for both connector nodes and verified local mount paths, including custom locations. It replaces the two native deletion entries only for valid CloudMount selections. Ordinary local folders keep Sheru's own menu.

The bridge preserves the original view and uses AppKit selection plus named Swift reflection, without instruction-address patches or stored-property offsets. The menu reads a short-lived background mount snapshot and kernel mount identity; operations invoke the existing absolute CLI with JSON stdin. Empty areas, mixed connections, synthetic status/history entries and unknown layouts opt out. Up to 256 selected nodes are supported. Delete rejects roots and read-only mounts, folds overlapping parent/child paths, confirms inside Sheru with Cancel as default, and uses operation IDs without automatic retries. An uncertain result explicitly asks the user to verify first and records its operation ID in the local unified log.

Version 0.2.7 adds native **添加到个人收藏 / 从个人收藏移除** for CloudMount folders. It writes the same `SheruFavorites` preference and `SheruFavoritesDidChange` notification as Sheru's native store, preserving order and labels. The sidebar supports directories; file selections do not advertise an invisible file favorite. A separate mount-UUID/relative-path map follows explicit mount-location changes and never resurrects a favorite removed through Sheru. Disconnected favorites remain available for reconnection.

Cmd+Backspace in a file list or icon view uses the same permanent-delete confirmation and durable operation IDs as the context menu. Text editing, terminal focus, unrelated files, read-only mounts and mount roots retain their appropriate boundaries. Pin/unpin/evict repaint status without rebuilding the listing. A successful deletion captures expanded directories, surviving selection and scroll position by mount UUID and relative path, then restores them onto refreshed node objects. Restoration is bounded and stops on input, navigation, remount or timeout. It does not use remote I/O from a badge or menu callback. Actual 0.2.7 GUI evidence and limitations are recorded in [the usability acceptance record](../../docs/usability-0.2.7.md).

Version 0.2.8 routes CloudMount file **Open**, **Cmd+O**, and list/icon double-clicks directly to the validated mounted file URL through Launch Services. `.ai` files open in the installed VectorCraft app; other files use their system default app. No Downloads copy, cache-blob URL, global file-association change, or eager content read is involved. Directory navigation and ordinary local files retain Sheru's behavior. Metadata and CLI checks run off the main thread, validate connection UUID/root/kernel generation, and reject traversal, symlinks, stale mounts and unsupported selections. Repeated requests are coalesced. Cached bytes remain served by CloudMount's local persistent layer; uncached content still needs a network read. VectorCraft's own ordinary-AI import warnings and save protections remain active; this integration does not claim lossless Illustrator conversion. Actual opening, editing and save checks are recorded in [0.2.8 acceptance](../../docs/local-open-0.2.8.md).

The exact official SHA256 is required by `patch-native.py`. It copies the source into a new staging path, adds an `LC_LOAD_DYLIB` in verified unused header padding, and signs the new library and copied main app locally. Hardened runtime and the original three entitlements are preserved; the nested extension runner retains its official bytes and signature. The main app's vendor signature and notarization no longer apply to the modified copy. Do not claim this is a vendor-supported API, distribute the patched Sheru bundle, or patch unknown newer builds. A vendor update can replace the bridge; restore the backed-up official app or prepare a newly reviewed bridge. See [0.2.3 verification and rollback](../../docs/sheru-native-0.2.3.md).

Version 0.2.5 adds a small AppKit overlay beside each visible file icon in native list and icon views. It uses the host's existing node and icon geometry, maps both connector and local mount paths, and reads only the allow-listed local CLI status snapshot. A cloud means online-only, a green check means offline-ready, a blue down arrow means downloading, blue circular arrows mean syncing or queued, an orange triangle means conflict, and red means error. The tooltip and accessibility label include the file name and state. A missing or stale snapshot never reuses an old success state. The overlay does not intercept clicks or modify file icons/xattrs.

Version 0.2.6 replaces the two-second, process-per-query polling with one owned `cloudmountctl --watch` process, reused across subscriptions and mounts. The worker replaces only changed interests, batches the actual encoded JSON within 64 KiB/256 paths, and cancels the previous HTTP stream when a subscription is replaced. The authenticated service sends an initial reset, changed paths/removals, and a 15-second heartbeat. Neither the watch nor its mount discovery enumerates mounted file contents or contacts a remote server. A 15-second local session/kernel discovery remains for mount appearance and recovery. Interrupted streams invalidate cached success and reconnect with a 3–15 second backoff; the bridge restarts only its own hung or exited helper.

The foreground scan runs every 0.5 seconds, inactive visible windows every 3 seconds, and a fully nonvisible app checks every 15 seconds and cancels file subscriptions. Occluded, minimized, and hidden views are skipped. Scans inspect at most 32 windows, 256 visible items per view, and 4,096 descendants per traversal; they compare one kernel mount-generation table before using cached badges. A path without a validated frame for 35 seconds gets unknown state. Grid nodes remain random-access rather than copying a large directory to `[Any]`. Status events update only cached paths, while the bounded scan paints them; unchanged state/labels are not rewritten. The four existing menu actions and permanent-delete confirmation/idempotency policy are unchanged. Single action CLI calls retain their hard deadline and private unlinked-file transport.

`SheruCompatibility.inspect()` checks the exact supported app/build, official payload and runner digests, bridge digest, strict code signatures, hardened runtime and original entitlements. An installed bridge alone does not prove it is loaded. After installing its hook, the runtime writes a private atomic marker under `~/Library/Application Support/CloudMount/Sheru-runtime/<pid>.json`; inspection verifies its PID, process start time, executable path/digest and bridge version/digest. A dead/reused PID, changed executable/library, malformed marker, symlink or public marker fails closed. The public result distinguishes `loaded`, `installedNotRunning`, `missing` and `unsupported`.

`SheruCompatibility.restoreOfficialBackup()` requires normal Sheru exit, validates the official 0.1.17 backup with SHA256 `59f8cba6239f1aa59dac3892d922516d30ceefdfa6e7df7d06a79f61cf6666db`, copies and revalidates a sibling staging bundle, rechecks the current target and running processes, then atomically exchanges the bundles. The previous application is preserved beside the restored app. An unknown current app or invalid backup is refused; no processes, SSH sessions, preferences or connector settings are modified. Restoration is an explicit UI action; building the bridge never invokes it.

Default backup discovery checks `Sheru-backups/Sheru.app` under CloudMount's application-support directory, then timestamp subdirectories from newest to oldest. Discovery is bounded and rejects symlinks inside the backup path; the root-owned macOS `/var` alias is handled explicitly so standard temporary-directory URLs remain usable. Every selected candidate still passes the complete official-bundle verifier. An explicit backup path is checked alone and never falls back. Inspection and restoration use the same selection policy, and an unavailable or invalid backup is explained in the compatibility detail.

Actual 0.2.5 native GUI checks cover the singleton sidebar, per-file online/ready/downloading/queued/conflict states, sorting, special file names, list/icon views and direct local mounted paths on an owned loopback fixture. A real divergent local/remote edit produced a persistent conflict and preserved both versions; a rate-limited download matched the remote SHA256. Ordinary local folders have no CloudMount overlays. Prior pin/unpin/evict and permanent-delete tests remain recorded separately. See [0.2.5 acceptance and installation](../../docs/sheru-badges-0.2.5.md); the runner simulation alone is not GUI evidence.

To build a separate, inspectable copy from the exact official app (this command does not install or launch it):

```sh
uv run python integrations/sheru/patch-native.py --source /Applications/Sheru.app --output /absolute/staging/Sheru.app
```

The output parent must exist. The script refuses existing output, application installation directories, modified/unknown sources, and duplicate patching. Preserve and verify a full official app backup before replacing an installed copy; quit Sheru normally before copying either app.

Version 0.2.11 also restores expansion, surviving selection and scroll after rename, paste, duplicate and our permanent-delete refresh, including the singleton connector root. Restoration waits for replacement row data, is bounded to eight seconds, and stops on user input, navigation or remount. Version 0.2.12 extends restoration to New Folder and New File, adds same-connection file/folder moves in the native list, and binds pending paste to the requested directory before dispatch. List drops use an in-process token, validate the mount and original mounted paths, refuse collisions, and preserve expansion after refresh. Cross-connection, external-source, Option-copy and icon-grid drops are outside this adapter. Copy Path and Reveal in Finder use validated original mount URLs. See [0.2.12 acceptance](../../docs/finder-actions-0.2.12.md). See [the behavior matrix and explicit limitations](../../docs/finder-behavior-0.2.11.md). Run `bash scripts/test-sheru-native.sh` for the native regression suites; passing these does not replace actual list/grid and connector/local-path UI checks.

## CLI executable and wire contract

The manifest allow-lists and `extension.js` invokes the final app-bundled executable at `/Applications/CloudMount.app/Contents/MacOS/cloudmountctl`. The connector uses that absolute path directly; it does not use `PATH` or create a symlink. The bundled Sheru executable contains the exact rejection text `is not in execTools`, and its manifest structure stores `execTools` as strings. The shipped ADB connector uses the basename `adb`, but that alone does not establish that only basenames are accepted. No `toolPaths` setting appears in the bundled application strings. The runner test verifies that the extension emits the exact absolute path declared in `execTools`; the simulated `host.exec` bridge cannot prove that the Sheru GUI host creates a process from that path. `install.sh` checks both app executables, copies the connector files into `~/.sheru/connectors/cloudmount/`, backs up the existing `tech.typesafe.sheru` preference domain (or records that it was absent), and sets only `SheruConnectors.cloudmount.validated` and `.enabled` to true through PlistBuddy and `defaults import`. It preserves the other exported preference values. It does not install or restart either application.

The runner test verifies that the `host.exec` request's `bin` exactly matches the manifest's absolute `execTools` entry and includes the expected JSON stdin. GUI execution of that absolute CLI path was separately verified in the prior mount-list and recoverable-trash pass; the new delete route is exercised separately through the packaged runner and real installed CLI.

The unchanged single-request mode starts one CLI process with no arguments. It receives one JSON object on stdin, terminated by newline and EOF, and returns one JSON object on stdout. Success is `{ "ok": true, "result": ... }` with exit status 0; failure is `{ "ok": false, "error": { "code": "...", "message": "..." } }` with nonzero exit status. The extension displays only the stable error code.

The native bridge's separate `--watch` mode accepts newline JSON commands without waiting for EOF:

```json
{"request":"watch","subscription":"s1","mountID":"<uuid>","paths":["relative/path",""]}
{"request":"unwatch","subscription":"s1"}
{"request":"refresh"}
{"request":"close"}
```

Each line is bounded to 65,536 bytes before a newline arrives. Subscription IDs are 1–80 ASCII letters/digits/underscore/hyphen; paths use the existing validation. A subscription holds at most 256 unique relative paths, with at most 64 subscriptions/4,096 paths per CLI. The stdout envelope has `version:1` and `event:mounts|snapshot|delta|heartbeat|unavailable|error`. Status events carry `subscription`, `mountID`, kernel `generation`, `revision`, changed `badges`, `removed`, and explicit allow-listed `status` flags. A snapshot replaces that subscription's cache; heartbeat retains it; unavailable invalidates it. No credentials, session tokens, server diagnostics or transfer filenames are forwarded. EOF/close cancels owned HTTP streams. The internal authenticated `POST /v1/watch` protocol is version 2, verifies service PID/volume ID and kernel generation, and always starts a reopened stream with `reset:true`.

Requests:

```json
{"request":"list"}
{"request":"list","mountID":"<uuid>","path":"relative/directory"}
{"request":"status","mountID":"<uuid>"}
{"request":"action","mountID":"<uuid>","path":"relative/path","action":"pin|unpin|evict|sync|delete","operationID":"<uuid>"}
{"request":"read","mountID":"<uuid>","path":"relative/path","offset":0,"length":65536}
{"request":"trash-list","mountID":"<uuid>"}
{"request":"restore","mountID":"<uuid>","operationID":"<receipt.id>"}
```

The top-level `list` result is an array of `IntegrationMount` objects with `mountID`, `root`, `readOnly`, and `state`. A mount-specific `list` result contains `mountID`, `root`, the requested relative `path`, and `items`; each file item's `path` is relative to the mount root and includes its directory prefix, with `size`, `isDirectory`, and `state`. The CLI validates mount ownership and mounted state. The connector further restricts paths to the returned mount root.

`status.result` exposes `mountID`, `root`, `online`, `paused`, `initialized`, `identityBlocked`, `readOnly`, `queued`, `uploading`, `errors`, `conflicts`, and `bytesUsed`. Sheru's `.cloudmount-status.json` view contains only these allow-listed status values. `read.result` contains `path`, `offset`, `bytesRead`, `size`, `eof`, and `dataBase64`; normal Sheru file reads use the local mounted path instead.

`trash-list.result` is `{ "items": [...] }`. Each historical `TrashItem` contains `id`, `originalPath`, `trashedPath`, `deletedAt`, `size`, and `isDirectory`. The receipt's `id` is the restore operation ID. A restore request contains exactly one of `operationID` or `trashID`, set to that receipt ID; this connector sends only `operationID`. The virtual `.cloudmount-trash` projection and restore command exist only for records created by earlier recoverable-trash behavior; new deletion never adds records there. `fs.delete` sends `request:"action"`, the mount UUID, a nonempty mount-relative path, `action:"delete"`, and a fresh client UUID `operationID` after the theme confirms deletion. It rejects mount roots, and returns the parent directory as the changed path so Sheru can refresh its listing. It never sends the legacy `action:"trash"`.

No CLI request accepts a caller-supplied endpoint, mount root, credential, or token. The CLI is allow-listed, invoked without shell arguments, and receives paths only in JSON stdin. Mount and receipt IDs are UUID-validated; relative paths reject traversal. Historical trash restore is exposed from the virtual `.cloudmount-trash` directory by receipt ID. The CLI/service owns retry idempotency and protection against deleting a newly created same-name file; the runner simulation verifies request construction, not those service guarantees.

## Installation and verification

After the final CloudMount app includes the CLI at the path above, quit Sheru and run `sh integrations/sheru/install.sh`. It copies `manifest.json` and `extension.js` into `~/.sheru/connectors/cloudmount/`, backs up the Sheru preference domain under `~/Library/Application Support/CloudMount/Sheru-preferences-backup/`, and sets only the CloudMount connector's `validated` and `enabled` Boolean preferences. It refuses to import preferences while Sheru is running. It does not install or restart the app; restart Sheru manually to load the connector.

Run the local runner protocol test with:

```sh
uv run python integrations/sheru/test_runner.py
```

The test launches the packaged Sheru runner and simulates its `host.exec` bridge using temporary local fixtures. It checks a singleton fs-provider and zero/one/multiple connections, duplicate-name UUID paths, unavailable mounts, `fs.delete` requests, UUIDs, no trash action, relative legacy locations, and rejected mount roots. It does not launch CloudMount, mutate real mounted files, or verify the service's delete semantics. See `docs/permanent-delete-0.2.1.md` for the separate real service, installed CLI, and UI checks; this simulation alone does not prove them.

Persistent-watch and compatibility contracts use independent mock streams/CLI processes and temporary app directories:

```sh
swift test --filter 'IntegrationWatchTests|SheruCompatibilityTests'
bash scripts/test-sheru-native.sh .test-work/sheru-native-tests watch actions navigation path-actions file-drag
```

Set `CLOUDMOUNT_SHERU_TEST_STAGE` only to a separately built staging app to enable the optional signed-bundle validation test. Also set `CLOUDMOUNT_SHERU_TEST_BACKUP` to the official backup to verify both real bundles and exercise the production verifier and atomic restore using temporary copies. These tests do not launch an app or change either source bundle or the installed application. Actual 0.2.6 GUI, loaded-marker and single-child-process acceptance is recorded separately in [the 0.2.6 verification record](../../docs/optimization-0.2.6.md); prior 0.2.5 screenshots do not establish the new stream's runtime behavior.

## AI content thumbnails (0.2.9)

Visible `.ai` files with complete local bytes receive asynchronous content thumbnails in list and icon views, both in connector nodes and mounted local directories. macOS Quick Look is attempted first; PDF-compatible AI can fall back to a rendered first PDF page. No generic-icon result is accepted as content. The existing sync badge stays above the thumbnail; the overlay never intercepts clicks.

Only visible items are scheduled; two renders run at once, images are capped at 256 pixels and 96 in-memory cache entries. Background metadata checks revalidate inode, size, nanosecond modification/change times and mount generation. Changes refresh within the next five-second check while visible. Failures, missing cache and unsupported AI retain the original icon and retry after 30 seconds; no content is prefetched for online-only files. Files over 256 MiB keep their original icon. No xattrs, global associations, or user documents are modified.

## Quick Look, Open With and drag-to-Favorites (0.2.9)

Space previews selected CloudMount files and folders using the native Quick Look panel. Space again or Escape closes the panel and restores file-view focus. Version 0.2.11 forwards single-selection arrow navigation to the actual list/grid and follows selection changes through validated, cancellable background updates; Left/Right still changes between multiple selected files. List tree expansion and grid geometry stay with AppKit. Command-Down opens CloudMount selections like Finder. Text input and the terminal keep their normal Space behavior. Validation uses authenticated status, complete-cache evidence when offline, safe mounted-file metadata and mount generation. Quick Look receives original mounted URLs, and the panel closes on an unmount/remount. The exact-build bridge routes public Quick Look control callbacks only for the current preview session's instances and restores their native behavior on exit.

Double-click, Open and Command-O apply to all ordinary CloudMount file types. Non-AI files use their system default application; AI defaults to VectorCraft. The **打开方式** submenu lists Launch Services handlers and **选择其他应用** opens an application chooser. Choosing an app applies only to that open, without changing system defaults or exporting a copy.

CloudMount folders can be dragged from the file pane onto the native Favorites group or an existing favorite. The bridge carries a short-lived in-process token, validates the source, mount generation and actual directory, then uses the same UUID/path-aware favorites storage as the context menu. Files, foreign pasteboards, stale mounts and symlink directories are not admitted through this adapter. Existing native non-CloudMount drags remain with Sheru.


Version 0.2.13 adds native list/grid drag and drop. Within a writable connection, a normal drag moves; holding Option copies. Between connections, from a read-only connection, and from local file URLs, the operation copies and retains the source. A directory drop targets that directory; grid blank areas target the displayed root. Existing destination names are refused before the batch starts, never overwritten. Mixed local/mounted source batches, symlinks, special files, expired identities and navigation still in progress are rejected. Metadata, CLI authentication and recursive copies run on the worker; no remote I/O occurs in drag validation. A later error stops remaining items and reports the completed count; a filesystem copy can leave partial destination content and does not delete the source.

New File and New Folder on CloudMount use exclusive creation, choosing `untitled.txt`, `untitled 2.txt`, or `untitled folder`, `untitled folder 2` without truncation. Existing files and directories both occupy a name; concurrent creators cannot overwrite each other. The action binds to the current browser location, authenticated UUID, and mount generation, and cancels if navigation changes before creation. Empty directories also support new items and imports. Expanded list directories, surviving selection and scroll are restored after refresh. See [0.2.13 validation](../../docs/file-operations-0.2.13.md) for actual runtime evidence and remaining limitations.

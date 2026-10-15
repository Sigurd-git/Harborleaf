# CloudMount 0.2.1：macOS NFS Trash 实测与产品可恢复回收站

> 交付策略更新：用户随后选择统一永久删除，build 5 已停用新建 CloudMount 回收记录。本文回收站描述保留为历史调查与迁移依据，当前入口、行为和验收以 [永久删除记录](permanent-delete-0.2.1.md) 为准。


日期：2026-10-14。主机：macOS 27.0.1 / 26A434；Xcode macOS SDK 27.0；调用用户：UID 501、GID 20。

## 已实现的 Go API 契约

用户在原生 NFS 探测之后授权实现产品可恢复回收站。Go 层及现有 HTTP 路由已写入；Swift UI/CLI 由 Parfit 接入，契约已直接发给该代理。路径使用卷内相对路径。控制路由实际位于 `Engine/cmd/cloudmount-service/main.go`，沿用现有 Bearer 认证；没有另建 `internal/control`。

| 请求 | 成功响应 | 语义 |
| --- | --- | --- |
| `GET /v1/trash` | `{ "items": [TrashItem] }` | 只列出当前已回收、未恢复项；空列表为 `[]` |
| `POST /v1/action`，`{ "action":"trash", "path":"folder/file.txt", "operationID":"可选客户端 UUID" }` | `{ "ok":true, "item":TrashItem }` | 移到 `.cloudmount-trash/<receipt UUID>/<basename>`；客户端 UUID 固定一次请求的重试身份 |
| `POST /v1/action`，`{ "action":"restore", "operationID":"receipt UUID" }` | `{ "ok":true, "item":TrashItem }` | 恢复到原路径，原路径已存在时拒绝；成功后从活动列表移除；重复恢复成功 |

`TrashItem` 必需字段为 `id`、`originalPath`、`trashedPath`、`deletedAt`（UTC RFC3339Nano 字符串）、`size`（目录为文件大小总和）、`isDirectory`。另外返回 `state`、`operationID`（底层同步操作 UUID）、可选 `restoredAt` 与 `restoreOperationID`。**恢复请求传 `item.id`；不要把返回的 `item.operationID` 当作回收记录 ID。** 同一客户端 UUID 绑定另一个源路径时拒绝；已恢复记录仍保留重试凭证。

action 失败返回 HTTP 409 与 `{ "error":"说明", "code":"..." }`，包括 `exists`、`needs_network`、`busy`、`invalid`、`forbidden`、`not_found`。认证失败为 HTTP 401。没有清空或永久删除 API；任何失败均不回退 `Remove`。

回收的节点移动、队列操作、UUID 记录、成员保护引用在同一个 SQLite WAL / `synchronous=FULL` 事务内提交，恢复也采用独立的 FULL 事务并在锁内拒绝替换。复用 Rename 的上传/移动及子项路径重写逻辑，额外保证目标目录创建的依赖。`trash_members` 独立保护引用在重开时加载至既有 `inuse` 检查，覆盖自动 trim、空间回收与手动 Evict；不增删 `pins`，不改变用户独立 pin 规则。恢复后释放回收保护，原有 pin 规则保留。

在线准备会枚举远端目录并下载需要的完整内容；本地未同步 mkdir 或已有待同步 rename 使用其本地已知命名空间。离线未知目录或未完整下载内容明确拒绝。已打开的源或准备期间发生并发打开会拒绝回收，以免应用继续写入已回收版本。已有非本应用 `.cloudmount-trash` 无论在首次枚举前还是随后出现，首次在线所有权检查均拒绝接管。普通创建、写入、移入/移出、删除和时间戳修改不能操作应用回收目录。

原路径的父目录仍须存在；接口当前不自动重建被用户另行移除的原始目录层级。数据库、缓存、回收目录没有永久清理流程，因此活动回收内容可超过常规缓存上限；遇到磁盘不足保留原件并返回失败。

## 产品回收站的验证

- Go 专用用例验证两个同名文件及嵌套目录的离线回收、SQLite 重开、字节读取与恢复；离线不完整内容拒绝；在线冷内容准备；稳定 UUID 重试；恢复本地同名冲突返回 `EEXIST` 并保留两份。
- 文件和目录的远端 Move 成功但响应丢失后，服务重开核验、重试、恢复均保持字节，远端原路径先移走、恢复后回收路径移走，没有 delete 调用。
- 四个子进程退出边界覆盖 trash/restore 的提交前后；没有运行 Close、rollback 或 WAL checkpoint，重开后回收记录与命名空间一致。
- 已同步回收内容重开后仍拒绝 Evict；用户 Unpin 不会撤销回收保护。缓存上限压到 1 byte 时，自动 trim 淘汰普通对照文件，仍保留回收内容并可离线恢复；恢复后普通未 pin 文件可 Evict，而原有 pin 文件仍不可 Evict。
- store、NFS server、service 最终 Go 回归通过（分别 106.173 s、8.451 s、0.029 s）。Trash 专用 race 检查最终通过（11.011 s）；包含联网远端同名恢复拒绝。主代理同一时间全套中冲突恢复大子树用例超时后，本任务在无其他测试并行时单跑 `TestStoreConflictRecoveryIsNotHiddenBeyondDispatchBatch` 通过（15.37 s），保留原有 30 s 断言期限；未改门槛或调度逻辑。此证据支持负载影响的解释，不能证明唯一原因。
- 真实 loopback WebDAV / HTTP 探针最终全部通过：认证、JSON 契约、稳定请求 UUID、同名隔离、文件与目录远端移动、断网后服务重开、离线恢复、重复恢复、`exists` 错误码与恢复后远端 SHA-256。证据：`/private/tmp/cloudmount-trash-probe-api-pzznmrnn/results.json`；此前完整通过记录为 `/private/tmp/cloudmount-trash-probe-api-luvv95bv/results.json`。测试服务 SHA-256 保存在各记录中。该探针没有挂载任何卷。

复现：`/Users/sigurd/.local/bin/uv run python scripts/trash-probe-api.py`。每次创建独立临时路径并将构建输出放入其中，退出时只停止本次进程，保留全部 fixture 文件及证据。第一轮脚本在碰撞准备时误将 import 的目标目录参数当成文件名，返回 409 / `not_found`；已修正，成功结论来自上述随后完整运行。Go API 完成不等于 Finder/Sheru UI 或原生 `trashItem` 已支持。

## 主代理冻结前需整合的小补丁

`scripts/trash-probe-sync-guard.patch` 是待主代理整合的 `sync.go` 两个局部 guard 与现有 `trash_test.go` 的一个冲突用例；本任务没有直接编辑 `sync.go`。通用冲突处理会重命名或替换节点，不能直接用于绑定节点/路径的活动回收记录。补丁令涉及活动 `trash_members` 的冲突只标记同步操作为 conflict，保留命名空间及完整内容，同时拒绝通用 keepLocal/keepRemote/keepBoth 处理该活动回收项。

补丁已在 `/private/tmp/cloudmount-trash-probe-sync-5k2na5rm/Engine` 独立源码副本中实际编译运行：`TestStoreTrashConflictProbeKeepsReceiptAndBytes` 的远端源变更、回收目标被远端占位两种情况均通过（0.104 s），保持记录与字节、拒绝通用 Resolve、离线重开后仍能恢复，未发出 delete。`patch --dry-run -p1 --input scripts/trash-probe-sync-guard.patch` 在共享工作区通过。最初手写 diff 行数不匹配导致 patch 报 malformed / unexpected end；已用实际源码差异生成，采用的是随后成功应用与测试结果。

建议冻结前整合此补丁并运行 `go test ./internal/store -run '^TestStoreTrash' -count=1`。这是普通回收路径之外的同步冲突保护，不能将尚未应用的补丁描述成已在共享源码生效。主代理需要继续决定远端冲突的产品恢复流程；当前策略优先保留记录与本地内容，并暂停有冲突的同步链。

## 决策结论

当前系统 NFSv3 卷上，正常 `FileManager.trashItem(at:resultingItemURL:)` 在本次所有目录、权限、所有者及挂载选项条件下均失败。预建 `.Trashes/501`、报告 sticky 权限、报告 root 所有者、`noowners`，都没有使系统识别废纸篓。失败为 `NSCocoaErrorDomain 3328`，底层 `NSOSStatusErrorDomain -120 (dirNFErr)`，描述与用户报告的 Sheru 错误一致。

同一 Swift 探针在新建 APFS 磁盘映像上成功，返回该卷 `.Trashes/501` 内的实际目的 URL；源路径消失，目的字节匹配，按返回 URL 恢复后字节匹配。因此已有可运行证据支持扩大文件系统呈现方案，不能交付一个“创建 .Trashes 即解决 Finder 与 Sheru”的 NFS 补丁。

这不是对所有 macOS 版本、所有 NFS 服务或所有远程文件系统的普遍证明。对本机、本项目系统 NFSv3 路径，已排除本次常见目录与权限条件。没有通过私有 API 或内核修改强行切换 `MNT_LOCAL`，因此不能把某一个 capability 位说成唯一拒绝条件。

## 隔离与写入边界

- 每次创建私有 `/private/tmp/cloudmount-trash-probe-*` 工作目录。远端只有本次新建的 loopback WebDAV fixture；SQLite/cache、NFS 端口、控制端口、测试服务和 Swift/C CLI 都独立。
- 从当前 Go 源码构建测试服务到临时路径。没有覆盖 `Engine/bin/cloudmount-service`、已有 `.build/debug/cloudmount-offline-check` 或已安装应用，没有启动性能 benchmark。
- 原生 API 探测阶段的权限/所有者假设只修改完整临时 Engine 源码副本；随后产品回收站按新增授权修改 store 与控制路由。没有编辑 Swift/app 或 NFS handler。
- 实际 NFS 包为 `Engine/internal/nfsserver`。任务指定的 `Engine/internal/nfs` 不存在；本次没有创建另一个 NFS 包，也没有编辑挂载根匹配/导出别名函数。
- 没有操作 UI、重启 Finder、改全局设置、访问真实 MSTE 或移除用户文件。测试源、日志、SQLite、恢复日志和 APFS 映像保留供核查。测试卷已正常卸载，APFS 映像已 detach。

## 原生 API 矩阵

下表的权限是内核 `lstat` 实际读到的值，不是创建时传入的期望值。每个失败病例都检查了源文件仍存在、字节未改变。

| 条件 | 实际 `.Trashes` | 实际 UID 子目录 | 系统 Trash 结果 |
| --- | --- | --- | --- |
| 当前源码，无回收目录 | 不存在 | 不存在 | 3328 / -120 |
| 当前源码，远端预建 0700 | 501:20 / 0700 | 501:20 / 0700 | 3328 / -120 |
| 当前源码，远端预建 1777 | 501:20 / 0700 | 501:20 / 0700 | 3328 / -120 |
| 当前源码，加 `noowners` | 501:20 / 0700 | 501:20 / 0700 | 3328 / -120 |
| 当前源码，加 `local` | 501:20 / 0700 | 501:20 / 0700 | 3328 / -120；`local` 未识别 |
| 临时源码副本，sticky 权限 | 501:20 / 1777 | 501:20 / 0700 | 3328 / -120 |
| 临时源码副本，root 所有者 | 0:0 / 1777 | 501:20 / 0700 | 3328 / -120 |
| root 所有者，完全使用应用原始挂载选项 | 0:0 / 1777 | 501:20 / 0700 | 3328 / -120 |
| 临时源码副本，匹配 APFS 对照权限 | 501:20 / 1311 | 501:20 / 0700 | 3328 / -120 |
| 新建 APFS 对照映像 | 系统创建 501:20 / 1311 | 501:20 / 0700 | 成功；移入、读取、恢复全部通过 |

主矩阵使用应用的 `port=<nfsPort>,mountport=<nfsPort>,tcp,nolocks,noatime,vers=3`，并增加 `soft,timeo=10,retrans=1` 以限制隔离探针的故障等待。`--production-mount-flags` 已实际复核应用完整原始选项集合，root:wheel 1777 条件仍返回3328/-120，源字节保持不变。

`mount -o local` 实际输出 `mount_nfs: warning: option "local" not known`，仍成功挂载，但 `MNT_LOCAL` 未设置；不能把返回码 0 当作 local 选项生效。`noowners` 改变 mount flags，仍无法定位系统 Trash。

## 系统属性与可信来源

| 属性 | 本项目隔离 NFS | APFS 对照 |
| --- | --- | --- |
| `MNT_LOCAL` / `NSURLVolumeIsLocalKey` | false | true |
| `NSURLVolumeIsReadOnlyKey` | false | false |
| `NSURLVolumeSupportsPersistentIDsKey` | false | true |
| `NSURLVolumeSupportsExtendedSecurityKey` | false | true |
| `NSURLVolumeSupportsRenamingKey` | false | true |
| `getattrlist` capabilities | `[2099974,34816,0,0]` | `[10186463,28274631,0,0]` |
| `getattrlist` valid masks | `[6295303,36863,0,0]` | `[134217727,33554431,0,0]` |
| `FSGetVolumeParms` `vMAttrib` | `940049416` | `1032` |
| `FSGetVolumeParms` `vMExtendedAttributes` | `549463090` | `327951411` |
| `FSFindFolder(volume,kTrashFolderType,false)` | -43 | 0 |
| `FileManager.url(.trashDirectory, appropriateFor: root, create: true)` | 3328，底层 POSIX 2 | 实际 `.Trashes/501` URL |

`NSURLVolumeSupportsRenamingKey` 指**卷名称**可否修改，不是卷内文件的 rename 能力；不能用它解释文件移动失败。本次 NFS 普通 rename、目录移动及恢复实际成功。[Apple 卷名称能力定义](https://developer.apple.com/documentation/foundation/urlresourcekey/volumesupportsrenamingkey)

Apple 的 `NSFeatureUnsupportedError` 文档明确以不支持 Trash 的卷为例，说明相关调用会返回失败；`trashItem` 返回的目的 URL 可用于访问可能已改名的回收项。[Apple 错误定义](https://developer.apple.com/documentation/foundation/nsfeatureunsupportederror-swift.var?changes=l_9)、[Apple trashItem 契约](https://developer.apple.com/documentation/foundation/filemanager/trashitem(at:resultingitemurl:))

当前 SDK `NSWorkspace.h:83-89` 说明 `recycleURLs` 可能显示进度及其他界面。为了遵守无 UI 约束，本次没有运行该调用；不能声称 `NSWorkspace.recycle`、Finder 菜单或 Sheru UI 已端到端验证。[Apple recycle 接口](https://developer.apple.com/documentation/appkit/nsworkspace/recycle(_:completionhandler:))

当前 SDK `Files.h:6007-6015` 的旧 `FSPathMoveObjectToTrashSync` 文档说明：卷不支持 Trash 时返回错误，对应 Finder 的立即删除情形。本次没有调用永久删除替代路径。

当前 `man mount` / `man mount_nfs` 及 SDK `sys/mount.h` 已核对：`MNT_LOCAL` 是系统内部“本地存储”标志；`nobrowse` 影响 GUI 可见性。APFS 对照用 `hdiutil attach -nobrowse -noautoopen`，Trash 仍成功，说明本次 `nobrowse` 条件本身没有阻止成功。

Apple 公布的 NFS 源码中，卷 capabilities/valid 由 macOS 客户端驱动合成，NFSv3 FSINFO 只供应协议可表达的属性；应用 Go handler 不能靠伪造某个返回字段就完整设置系统卷能力。该公开源码不是本机 macOS 27 的逐字源码，只用于交叉理解，不替代本机实测。[Apple NFS vfs_getattr 实现](https://github.com/apple-oss-distributions/nfs/blob/main/kext/nfs_vfsops.c#L840-L1015)

## 可恢复软删除原型

另一个测试在**未修改 store 的当前服务源码**上验证普通 NFS rename 所需的持久化基础。它是自定义回收原型，不能使正常 `trashItem` 成功。

1. 准备 `alpha/same.txt`、`beta/same.txt`、`bundle/nested/child.bin`。通过隔离 NFS 预读文件、枚举目录，使所有测试内容和路径有明确本地缓存基线。
2. 暂停仅此测试服务的同步，终止仅此 WebDAV fixture，确保后续操作不能访问任何实际远端。
3. 为每项创建独立 `.Trashes/501/<UUID>/manifest.json` 与 `item`，先保存原路径、inode、SHA-256 清单，再以 NFS rename 移入 `item`；两个同名文件使用不同 UUID。
4. 正常卸载测试卷、停止测试服务。只读检查 SQLite：三个 `move` 及对应 `mkdir/upload` 持久化为 queued；无 `delete` 操作，`deletedNodeCount = 0`。
5. fixture 保持关闭，重新启动同一 SQLite store，再挂载。状态 `online=false, paused=true, initialized=true`，queued 为 9。三项回收内容的 SHA-256 和 inode 均与原始一致。
6. 在第一个原路径创建新版本，尝试正常 `FileManager.moveItem` 恢复。实际返回 `NSCocoaErrorDomain 516` / `NSPOSIXErrorDomain 17 (EEXIST)`，回收项和新版本均保留。将本次新版本另存为 `same-new-version-kept.txt` 后，再恢复三项原始内容；内容、inode 校验通过，回收 `item` 路径消失，所有 manifest 保留。

此原型未验证远端重新连接后的所有 move 链重放，也未测试 SIGKILL / 断电边界、冷目录离线入 Trash 或并发写入。manifest 创建与命名空间移动是多个事务，生产实现必须将 Trash 元数据和节点移动写入同一 SQLite 事务。恢复的原路径冲突需要 store 锁内禁止覆盖；原型中的不存在检查只适合无并发的隔离 fixture。

## 给主代理的整合建议与发现（8 条）

1. **系统 Trash 拒绝已经复现。** 位置：Swift `trashItem` 探针及系统废纸篓定位；证据：目录存在、0700/1777/1311、root/501 所有者均失败 3328 / -120，APFS 同探针成功。建议：停止把创建目录作为最终修复；未解决：本机系统驱动的完整私有拒绝条件没有公开可用的单一开关。
2. **store 权限不会持久化。** 位置：`Engine/internal/store/filesystem.go:34,303,655`；证据：目录 `Mode()` 固定 0700，`Chmod` 仅 Stat，远端 1777 读回700。建议：若未来需要真实 POSIX 权限，应设计持久化权限与 NFS 属性转换；未解决：即使临时修正权限本次原生 Trash 仍失败。
3. **Go FileMode 的 sticky 表示不能直接作为 POSIX sticky 位。** 位置：go-nfs v0.0.4 `file.go:89-94`；证据：直接 `FileMode=uint32(info.Mode())`，第一次只返回 `os.ModeSticky|0777` 时内核读回777；临时添加低位01000后读回1777。建议：若改正式 NFS 属性，做完整 POSIX 位转换，不交付试验中的低位混用；未解决：正式包在指定写入范围外，本次未修改。
4. **卷名与 Trash 能力不同。** 位置：NFS `Mount` 匹配、Swift/config `exportName` 接线；证据：系统卷能力不是卷名字符串，NFS `local` 选项未识别。建议：Noether 可以独立继续友好卷名；未解决：卷名接线完成后仍须原生 API 验收，不能由友好名称推导 Trash 可用。
5. **产品回收站已按后续授权实现。** 位置：`Engine/internal/store/trash.go`、`filesystem.go` 与 service 路由；证据：同名隔离、离线持久恢复、HTTP 与远端字节验证通过。建议：Swift/CLI 使用本文开头的契约接线；未解决：原路径父目录被另行删除时不自动重建。
6. **不能将 Remove 当作 Trash。** 位置：`Engine/internal/store/filesystem.go:377`；证据：Remove 将节点标记 deleted，已有远端对象进入 delete 队列。建议：Trash 必须走保留身份的移动或专门的软删除事务，失败保留原件，不回退 Remove；未解决：任何“立即删除”入口均不是本任务验收路径。
7. **恢复要禁止覆盖。** 位置：store Rename 对已有 target 的替换分支、Swift `moveItem` 对照；证据：普通 Rename 支持替换，正常 FileManager 恢复碰撞实测516/EEXIST。建议：生产 Restore 在事务锁内校验原路径空闲，冲突保留双方并让用户选择；未解决：未验证远端并发占位的完整原子性。
8. **Finder 自定义菜单不能修复 Sheru 原生按钮。** 位置：应用入口和文件系统呈现；证据：原生 `trashItem` 在进入自定义回收接口前已返回3328。建议：用户要求正常系统 Trash 时，优先建立系统认可的本地呈现或 File Provider 独立原型，再以普通 FileManager 调用验收；未解决：APFS 实验仅证明本地卷支持系统 Trash，未证明整套远端同步、按需读取和恢复可直接迁移。

## 复现入口

```sh
cd /Users/sigurd/Documents/Projects/cloudmount
/Users/sigurd/.local/bin/uv run python scripts/trash-probe.py
/Users/sigurd/.local/bin/uv run python scripts/trash-probe.py --permissions-prototype --single-case
/Users/sigurd/.local/bin/uv run python scripts/trash-probe.py --root-owned-prototype --single-case
/Users/sigurd/.local/bin/uv run python scripts/trash-probe.py --permissions-prototype --reported-trash-mode 1311 --single-case
/Users/sigurd/.local/bin/uv run python scripts/trash-probe.py --root-owned-prototype --single-case --production-mount-flags
/Users/sigurd/.local/bin/uv run python scripts/trash-probe.py --apfs-control
/Users/sigurd/.local/bin/uv run python scripts/trash-probe.py --recovery
```

每次在 stdout 输出新证据目录，结果保存为 `results.json`。`--rclone /absolute/path/to/rclone` 可指定已存在的程序；它只用于 obscure 本次公开 fixture 密码，不启动挂载服务。CLI 源文件为 `scripts/trash-probe.py`、`scripts/trash-probe.swift`、`scripts/trash-probe-capabilities.c`。

## 实际证据

| 内容 | 本次保存位置 |
| --- | --- |
| 当前源码的完整五条件矩阵 | `/private/tmp/cloudmount-trash-probe-kawml_8f/results.json` |
| sticky 1777 的实际 NFS 权限复核 | `/private/tmp/cloudmount-trash-probe-efyoch6d/results.json` |
| root:wheel 1777 NFS 条件 | `/private/tmp/cloudmount-trash-probe-wd6yf212/results.json` |
| 应用原始挂载选项+root:wheel 1777 | `/private/tmp/cloudmount-trash-probe-kby_0fmg/results.json` |
| 1311 匹配 APFS 目录模式复核 | `/private/tmp/cloudmount-trash-probe-j2051l_g/results.json` |
| APFS 成功、返回URL、读取、恢复 | `/private/tmp/cloudmount-trash-probe-niewnncd/results.json` |
| 离线回收、SQLite重开、真实恢复碰撞错误与恢复 | `/private/tmp/cloudmount-trash-probe-jaygf6t5/results.json` |

离线恢复测试的隔离服务 SHA-256：`e0e946edeabca573d38deb314e3c49f29597c465b3a7f83fbf3f1fd8572744f0`；Swift CLI SHA-256：`3ba13a080ee064a1b02db31f5242a8544ed1d258aed5b0963fe4f79a6754b7fe`。它们是测试构建的指纹，不是生产二进制指纹。

开发中遇到的探针问题均已修正：最初 fixture 启动缺少必需的 `--key`；Foundation 将 `/private/tmp` 标准化为 `/tmp`，导致过严的隔离路径断言提前退出；首次仅设置 Go `os.ModeSticky` 并没有让内核看到01000；增加指纹时曾在 Swift 编译前取变量，产生 `UnboundLocalError`。这些运行不用于矩阵成功/失败判定。所有采用的结论都来自随后实际执行完整的有效探针。

原生 NFS Trash 未达到成功验收。新增授权下，产品回收站源码、测试与 Go API 已实现，见文档开头；未提交、安装或操作真实应用。Swift/Sheru 入口与最终安装验收由主代理负责。


## 主工作区最终整合

上述 `trash-probe-sync-guard.patch` 已应用到主工作区的 `sync.go` 与 `trash_test.go`，并已包含在最终服务构建中。主工作区 `go test ./internal/store -run '^TestStoreTrash' -count=1 -timeout 90s` 通过，9.250 s；日志 `.test-work/optimization-0.2.1/trash-final.log`。上文“待整合”仅描述此前独立代理交接时的状态。

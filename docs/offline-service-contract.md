# Harborleaf 离线文件服务接口

服务版本为 `2`。Swift 宿主启动 `harborleaf-service`，通过已取消链接的私有标准输入传入一个 JSON 配置。参数只包含 `--nfs-port` 和 `--control-port`，凭据不进入参数、日志或持久会话。

配置字段：`version`、`volumeID`（连接 UUID）、`identity`（含解析后 SSH 目标的 SHA-256）、`storePath`、`mountPath`、`token`、`readOnly`、`cacheBytes`、`minFreeBytes`、`directoryTTLSeconds`、`transfers`、`remote`（Go remote.Config）。`remote.options` 沿用 rclone 后端配置，密码已 obscure。

控制服务只监听 `127.0.0.1`，每个请求必须带 `Authorization: Bearer <token>`，请求 JSON 限制 1 MiB；完整状态响应没有固定字节上限；macOS 控制客户端在成功响应超过 16 MiB 时记录性能提示，仍读取完整状态。普通控制请求超时为 5 秒，批量导入允许最多 30 分钟，期间每个已复制文件分别持久进入同步队列。`GET /v1/status` 返回对象，不包 envelope：`version`、`pid`、`volumeID`、`online`、`paused`、`initialized`、`identityBlocked`、`bytesUsed`、`queued`、`uploading`、`errors`、`outOfSpace`、`speed`、`bytesTransferred`、`pinTotal`、`pinReady`、`conflicts`、`conditionalWrites`、`lastError`、`transfers`、`badges`。

每项 transfers 字段：`id`（稳定操作 UUID）、`path`、`kind`、`state`、`bytes`、`total`、`tries`、`error`。badges 是相对路径到 ready/downloading/online/pending/conflict/error 的映射。

macOS 在操作前使用 `GET /v1/status?desktop=1&transfers=0` 校验身份，不取全卷文件明细。连接概览使用 `GET /v1/status?mac=1`，获取连接状态、队列总计、传输页、缓存统计和固定下载进度。`cached` 只含传输项，`cachedFileCount` 是全卷已完整下载的文件数；未返回某路径表示该响应没有提供它的文件状态。请求同时附带 `desktop=1&transfers=1`，让仍在运行的旧服务也只返回摘要与传输页。Finder 使用 `POST /v1/finder-status`，请求 `{paths:[相对路径]}`，最多 256 项，返回这些路径的徽标。目录徽标包含未被请求的后代的待上传、失败或冲突状态。该接口不访问远端。

`POST /v1/action` 接受 `{action,path?,source?,operationID?,resolution?}`。action 为 `pin`、`unpin`、`evict`、`pause`、`resume`、`retry`、`sync`、`import`、`resolve`、`flush`、`shutdown`。路径为连接根目录内相对路径；空字符串表示根目录。import source 为本地绝对路径，目录内容复制到 path，单个文件使用 source 名称。操作成功返回 `{ok:true}`，错误返回非 2xx `{error:"可读错误"}`。pin/sync 在持久事务记录后即返回，实际工作在后台执行。flush 只保证本地持久化。

NFS 文件句柄包含持久 volumeID 与节点 ID，内容版本更新和目录重命名不更换句柄。删除重建产生新的 ID。系统 NFS 对本地持久化成功的写入返回 FILE_SYNC；没有完整内容的已有文件禁止离线写入。未知目录离线返回需要联网，已有目录离线保留命名空间。

## 本机存储明细和回收

macOS 先用摘要状态校验服务版本、PID 和卷 ID，再向同一服务的 `POST /v1/action` 发送仅含 `action` 的对象。`storageReport` 只读，`reclaimStorage` 回收已删除文件的安全残留和数据库空闲页，`releaseCache` 只释放可重新下载且没有离线保留的普通文件副本。三项均按连接执行，不接受指定路径。旧服务拒绝这些操作时，客户端提示用户在同步完成后安全断开再连接。常规状态和 Finder 轮询不请求存储明细。

成功响应为 `{ok:true,storage:{…}}`。`storage.bytesUsed` 与状态的同名字段采用相同口径，内容文件和上传快照按已分配字节统计，SQLite 主文件和 WAL 按文件长度统计。明细按以下七项互斥归类，全部为字节数。

| 字段 | 内容 |
| --- | --- |
| `offlineBytes` | 受离线保留规则覆盖的现存文件副本 |
| `cacheBytes` | 可释放的普通副本 |
| `protectedBytes` | 使用中、未完成同步、有修改或冲突、涉及恢复、归属不明等需要保护的副本，优先于其他内容分类 |
| `deletedBytes` | 已删除且通过保护检查的本机副本 |
| `databaseFreeBytes` | SQLite 空闲页数乘以页大小，最多计入主文件与 WAL 的总长度 |
| `databaseBytes` | 主文件与 WAL 总长度减去空闲页字节数，包含写入记录 |
| `snapshotBytes` | 上传快照，可能来自已结束的任务 |

`snapshotCount` 为快照文件数。`rootPinned`、`pinRules` 和 `exclusions` 分别表示根目录是否设为离线保留、保留规则数和排除规则数。身份校验受阻时 `identityBlocked` 为真，清理请求返回 `409 identity_changed`。`databaseDeferred` 为可选字段，`busy` 或 `space` 分别表示旧库整理需等待空闲或更多临时空间。此时可单独清理安全的删除残留。`releasedBytes` 为操作前后本连接两次实测用量之差，最小为零。并发写入和日志会影响该值。失败或中断后客户端应重新读取明细，已完成的批次仍生效。

离线规则按最近祖先继承，排除的子树中仍可有独立保留项。两种回收都不改动规则、操作队列、写入块、历史恢复记录或上传快照。清理时在命名空间锁内重新验证候选，先持久提交副本可用性和范围的变更，再移除对应本机内容文件。旧库转换在无未结束的任务且有足够空间时进行，保留校验用的临时恢复副本。日常维护分批回收空闲页和删除残留，不依赖缓存超限。

## 共享目录身份恢复（0.2.14）

以下章节所述共享目录恢复继续使用独占的维护进程。新界面的队列诊断、离线导出与独立连接测试见文末。

身份阻止时 `resume` 返回 409 `identity_changed`，客户端允许 30 秒等待原目标探测。显式确认换节点后使用独立维护参数 `--rebind-shared-directory`，沿用私有配置 stdin，不传端口、不监听控制或 NFS。维护程序独占已卸载存储，以最多 8 路只读请求核验全部缓存路径及已缓存字节；无未同步操作或冲突且非空内容一致时原子更新身份。成功 stdout 为 `{ok:true,verifiedFiles,verifiedBytes}`；失败为 `{ok:false,code}`，固定 code 包括 `pending_writes`、`content_mismatch`、`insufficient_cache`、`invalid_state`、`unavailable`。stderr 进度仅含核验数量和字节数。事务提交是成功边界；若提交后进程回执丢失，宿主重新挂载核对实际状态，不假定事务未提交。

0.2.15 起，身份阻止期间 `resolve` 接受 `keepBoth` 和 `keepRemote`：二者只记录决定，不访问远端；`keepLocal` 会排队上传，仍要求连接可写且未被阻止，只读存储返回 EROFS。恢复核验时，远端版本晚于缓存基线、且没有本地未同步修改的文件按普通目录刷新处理：采用新基线、删除旧缓存字节，固定规则随后重新下载；这些文件不计入已核验字节。已上传过的冲突副本可以保留，从未上传的冲突副本仍返回 `pending_writes`。路径缺失、类型变化，以及版本未变而字节不同，仍返回 `content_mismatch`。成功 stdout 增加 `remoteUpdatedFiles`。

身份阻止只暂停同步和远端读取，NFS 继续提供完整缓存。新建、拖入、移动和复制等写入仍在身份阻止时拒绝。

## 永久删除（0.2.1 build 5）

`POST /v1/action` 的 `delete` 需要非空相对 `path` 与 UUID `operationID`；递归目录在同一个本地事务中登记。返回 `{ok:true,item:{operationID,path,isDirectory,acceptedAt}}` 表示本地已持久接受，不代表远端已完成。同 ID 同路径重试返回既有回执；不同路径复用 ID 会拒绝。未知目录需要联网，根目录和内部历史回收路径不可删除。

旧 `trash` 返回 409 `trash_disabled`；不将旧软删除意图转换为永久删除。`GET /v1/trash` 和 `restore` 仅用于历史回收记录。身份验证、只读规则、离线同步和远端冲突保护继续生效。

## 状态订阅与同步测量（0.2.6）

`GET /v1/status` 额外返回 `syncConcurrency` 和 `syncStages`。后者按阶段记录累计次数、累计毫秒与最近最多 64 次采样的 P95，不含路径和认证信息。`transfers` 为初始预算：小于 4 时保留上限，否则最多增长至 `min(32, transfers * 2)`；服务器过载和重试会降低并发，不改变已持久化的队列及依赖关系。

`POST /v1/watch` 仍需 Bearer 令牌，接受 `{paths:[相对路径]}`，限制 256 项与 64 KiB JSON，同一服务最多 16 条状态流。响应为逐行 JSON：首次 `reset:true` 包含当前选中路径，随后发送变更 `badges`、`removed`、单调 `revision`、服务 PID 与 volumeID，以及在线、暂停、空间和队列标志；空闲每 15 秒心跳。写入 SQL 事件触发唤醒，2 秒本地补查捕获不经过 SQL 的状态变化。此接口不访问远端，不枚举挂载目录，路径缺失不会沿用旧的成功状态。

`harborleafctl --watch` 接受每行一个命令：`watch` 携带 `subscription`、`mountID`、`paths`；`unwatch` 携带 `subscription`；`refresh` 刷新会话与内核挂载身份；`close` 关闭全部订阅并退出。每行最多 64 KiB。它只提供状态读取，不接受删除等写操作；替换订阅先取消旧流，断线或挂载代次改变立即失效缓存。一次性操作继续使用既有接口。

WebDAV `directory_sync` 表将目录节点、原路径及 RFC 6578 token 一起持久化。事务只在完整解析、校验且未跳过受保护本地变更时推进 token。失效 token 重取基线，不支持 REPORT 的目录回退 `List`，目录重命名后不复用旧路径 token。

## 文件打开的完整缓存状态（0.2.8）

`GET /v1/status` 的 `transferPresentation.badgeOverrides` 是可选的显示字段，按相对路径记录显示用徽标。当 WebDAV 拒绝指定的 `.DS_Store` 上传时，Finder 的按需接口应用同一过滤规则。原始 `badges`、状态订阅和待写入队列保留原值。

`GET /v1/status` 的可选 `cached` 字段为相对路径到布尔值的映射，仅包含未删除的普通文件。值来自持久节点的 `complete` 状态，与是否固定、pending/conflict/error 徽标独立；目录不被当作完整文件。此查询不读取内容，也不访问远端。CLI `status.result.cached` 按请求的 `paths` 过滤并校验相对路径；旧服务缺失字段时不伪造完整性。

## 全队列诊断与离线准备进度

服务与状态订阅保留原有 `queued`、`uploading`、`errors` 和 `conflicts` 的计数方式。旧字段 `errors` 包含有上次错误文字的排队操作，其中有些仍可自动恢复。`GET /v1/status` 新增以下字段。较旧的服务会省略这些字段。

| 字段 | 含义 |
| --- | --- |
| `retrying`、`verifying`、`needsAttention` | 全队列中等待自动重试、核验提交回执、需要干预的操作数。这三项互斥，各自计操作数。冲突仍单独计入 `conflicts`。至少尝试两次且最近一次明确返回认证、权限、主机信任或协议能力错误的任务列为需要干预，原调度仍会安全重试。未知持久状态也列为需要干预。 |
| `nextAttemptAt` | 可选的 Unix 秒。在线且同步开启时，仍在退避的自动任务中最早可再次尝试的时间。任务依赖、重新断网及服务器限流均可延迟实际调度。 |
| `missingPins` | 按路径排序，最多 50 个已知但尚未离线就绪的固定项目。目录也计入，空字符串代表挂载根目录。总数取 `pinTotal - pinReady`。尚未列出过的目录可能还有未知子项。 |
| `freeBytes`、`minimumFreeBytes`、`spaceShortfallBytes` | 查询时可测的可用空间、下载保留空间，以及最近一次受阻的下载申请按当前可用空间尚缺的字节数。第三项仅在空间阻止下载且仍有差额时返回。 |
| `lastSaveFailedAt`、`lastSaveFailureCode`、`lastSaveFailurePath` | 本次服务运行中，最近一次确实因空间或本机 I/O 问题未提交的文件写入或截短。时间用 Unix 秒，原因分别为 `local_space` 或 `local_io`，可定位时返回挂载相对路径。这是一条已发生的事件。下载空间阈值、身份暂停、目录操作或应用尚未实际交给文件系统的编辑均不产生该事件。 |

传输项的 `reasonCode` 和 `nextAttemptAt` 为可选字段。已知远端原因包括 `network`、`authentication`、`permission_denied`、`host_trust`、`directory`、`unsupported` 和 `identity_changed`。未知操作状态返回 `unknown_state`。服务从全队列统计，传输明细上限仍为 500 条持久操作，冲突优先。用户点击重试会提前已允许调度的操作，身份保护和操作依赖仍然生效。自动重试与核验时，主状态与订阅的文件徽标为 `pending`。需要干预的任务显示 `error`。文件能否离线打开仍以 `cached` 为准。

冲突项可返回 `conflictOriginal` 与 `conflictCopy`。每个对象含 `path`、`size`、`modifiedAt`（Unix 秒）、`isDirectory` 和 `complete`。服务根据当前本机命名空间核对原节点与独立冲突副本，找不到对应项目时省略该对象。移动冲突对照其目的路径。客户端应在实际定位或打开时再次校验挂载身份及路径。

## 导出未同步修改

在已认证的控制接口提交 `{"action":"export","path":"/本地已有的普通目录"}`。这里的 `path` 是绝对路径。macOS 服务核对挂载类型并拒绝向网络卷及本连接的私有存储导出。父目录中每次新建一个权限为 0700 的 `Harborleaf-Recovery-<UUID>` 目录。成功响应为 `{ok:true,directory,completeFiles,incompleteFiles}`。客户端应允许批量导出耗时。服务在一致的本机视图下读取，较大导出期间挂载操作可能等待。导出时服务不发起远端请求，也不变更原队列。

`manifest.json` 包含 `version:1`、`volumeID`、`operations` 与 `files`。操作清单保留操作 ID、类型、状态、原路径和可选目的路径，包括移动或删除意图。文件清单使用当前路径、字节数和完整性标志。完整文件通常位于 `files/<当前路径>`，清单记录实际相对 `output` 及 SHA-256。同名冲突或无法安全使用原名时采用独立的节点目录。部分文件只输出可从本机证明的片段，`parts` 记录各片段的路径、起止偏移和 SHA-256，`missingRanges` 记录半开区间 [start, end) 中的缺失字节。已解除路径关联但仍有保留修改的项目标记 `unlinked`。导出和普通本地读取共用同一套写日志与截短合成逻辑。

## 首次连接诊断

独立程序 `harborleaf-service --probe-connection` 从私有 stdin 读取 `{version:2,remote:...}`，也接受宿主提供的完整配置。它使用正常连接相同的认证与信任设置，查询远端根目录并验证可以列出目录，随后退出。它不会打开或创建离线库、启动 NFS 或写入远端文件。

stdout 成功返回 `{"ok":true,"code":"ok"}`，失败返回 `{"ok":false,"code":"固定分类"}` 并以非零状态退出。普通首次启动失败则在本次私有日志追加 `HARBORLEAF_STARTUP <code>`。宿主应只检索本次启动偏移以后的记录。分类包括 `authentication`、`permission_denied`、`host_trust`、`directory`、`network`、`identity_changed`、`unsupported`、`configuration` 和 `service_start`。服务器未给出具体原因时显示出错阶段，EOF 或网络超时本身不能证明凭据或主机密钥有误。

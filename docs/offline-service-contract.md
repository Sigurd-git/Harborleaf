# CloudMount 离线文件服务接口

服务版本为 `2`。Swift 宿主启动 `cloudmount-service`，通过已取消链接的私有标准输入传入一个 JSON 配置。参数只包含 `--nfs-port` 和 `--control-port`，凭据不进入参数、日志或持久会话。

配置字段：`version`、`volumeID`（连接 UUID）、`identity`（含解析后 SSH 目标的 SHA-256）、`storePath`、`mountPath`、`token`、`readOnly`、`cacheBytes`、`minFreeBytes`、`directoryTTLSeconds`、`transfers`、`remote`（Go remote.Config）。`remote.options` 沿用 rclone 后端配置，密码已 obscure。

控制服务只监听 `127.0.0.1`，每个请求必须带 `Authorization: Bearer <token>`，请求 JSON 限制 1 MiB；状态响应允许 16 MiB，以容纳大目录徽标。普通控制请求超时为 5 秒，批量导入允许最多 30 分钟，期间每个已复制文件分别持久进入同步队列。`GET /v1/status` 返回对象，不包 envelope：`version`、`pid`、`volumeID`、`online`、`paused`、`initialized`、`identityBlocked`、`bytesUsed`、`queued`、`uploading`、`errors`、`outOfSpace`、`speed`、`bytesTransferred`、`pinTotal`、`pinReady`、`conflicts`、`conditionalWrites`、`lastError`、`transfers`、`badges`。

每项 transfers 字段：`id`（稳定操作 UUID）、`path`、`kind`、`state`、`bytes`、`total`、`tries`、`error`。badges 是相对路径到 ready/downloading/online/pending/conflict/error 的映射。

`POST /v1/action` 接受 `{action,path?,source?,operationID?,resolution?}`。action 为 `pin`、`unpin`、`evict`、`pause`、`resume`、`retry`、`sync`、`import`、`resolve`、`flush`、`shutdown`。路径为连接根目录内相对路径；空字符串表示根目录。import source 为本地绝对路径，目录内容复制到 path，单个文件使用 source 名称。操作成功返回 `{ok:true}`，错误返回非 2xx `{error:"可读错误"}`。pin/sync 在持久事务记录后即返回，实际工作在后台执行。flush 只保证本地持久化。

NFS 文件句柄包含持久 volumeID 与节点 ID，内容版本更新和目录重命名不更换句柄。删除重建产生新的 ID。系统 NFS 对本地持久化成功的写入返回 FILE_SYNC；没有完整内容的已有文件禁止离线写入。未知目录离线返回需要联网，已有目录离线保留命名空间。

## 永久删除（0.2.1 build 5）

`POST /v1/action` 的 `delete` 需要非空相对 `path` 与 UUID `operationID`；递归目录在同一个本地事务中登记。返回 `{ok:true,item:{operationID,path,isDirectory,acceptedAt}}` 表示本地已持久接受，不代表远端已完成。同 ID 同路径重试返回既有回执；不同路径复用 ID 会拒绝。未知目录需要联网，根目录和内部历史回收路径不可删除。

旧 `trash` 返回 409 `trash_disabled`；不将旧软删除意图转换为永久删除。`GET /v1/trash` 和 `restore` 仅用于历史回收记录。身份验证、只读规则、离线同步和远端冲突保护继续生效。

## 状态订阅与同步测量（0.2.6）

`GET /v1/status` 额外返回 `syncConcurrency` 和 `syncStages`。后者按阶段记录累计次数、累计毫秒与最近最多 64 次采样的 P95，不含路径和认证信息。`transfers` 为初始预算：小于 4 时保留上限，否则最多增长至 `min(32, transfers * 2)`；服务器过载和重试会降低并发，不改变已持久化的队列及依赖关系。

`POST /v1/watch` 仍需 Bearer 令牌，接受 `{paths:[相对路径]}`，限制 256 项与 64 KiB JSON，同一服务最多 16 条状态流。响应为逐行 JSON：首次 `reset:true` 包含当前选中路径，随后发送变更 `badges`、`removed`、单调 `revision`、服务 PID 与 volumeID，以及在线、暂停、空间和队列标志；空闲每 15 秒心跳。写入 SQL 事件触发唤醒，2 秒本地补查捕获不经过 SQL 的状态变化。此接口不访问远端，不枚举挂载目录，路径缺失不会沿用旧的成功状态。

`cloudmountctl --watch` 接受每行一个命令：`watch` 携带 `subscription`、`mountID`、`paths`；`unwatch` 携带 `subscription`；`refresh` 刷新会话与内核挂载身份；`close` 关闭全部订阅并退出。每行最多 64 KiB。它只提供状态读取，不接受删除等写操作；替换订阅先取消旧流，断线或挂载代次改变立即失效缓存。Sheru 共用一个自有进程，在不可见时取消文件订阅；一次性操作继续使用既有接口。

WebDAV `directory_sync` 表将目录节点、原路径及 RFC 6578 token 一起持久化。事务只在完整解析、校验且未跳过受保护本地变更时推进 token。失效 token 重取基线，不支持 REPORT 的目录回退 `List`，目录重命名后不复用旧路径 token。

## 文件打开的完整缓存状态（0.2.8）

`GET /v1/status` 的可选 `cached` 字段为相对路径到布尔值的映射，仅包含未删除的普通文件。值来自持久节点的 `complete` 状态，与是否固定、pending/conflict/error 徽标独立；目录不被当作完整文件。此查询不读取内容，也不访问远端。CLI `status.result.cached` 按请求的 `paths` 过滤并校验相对路径；旧服务缺失字段时不伪造完整性。Sheru 的离线打开以完整缓存为准，因此未同步的本地编辑仍可重新打开。

# CloudMounter 调查与实现选择

调查对象：`/Applications/CloudMounter.app`，版本 4.18，build 2513。主 Mach-O SHA256：`d93a662a0c542826e8dc1e36474bb3201b179353a7d6f39553e192e9cd111a44`。REA 使用 Hopper，ARM64 slice。未读取或导入原软件的真实账户或凭据，未改动其程序。

| 问题 | 证据与结论 | 状态 / 限制 |
|---|---|---|
| 实际交付内容和挂载组件 | Bundle Info.plist 和 MountProvider.appex Info.plist：`com.apple.fileprovider-nonui`；upload/download pipeline depth 均为 5 | 已观察包配置，不能据此断定所有操作的运行路径 |
| 三个协议相关组件 | REA `ev_95f6da59e66aef7ba4714ac1b6e0fa2b88d5151c50676b2191e96e2ff140454f`：WebDAVConnection、SFtpConnection、ftp 参数等 typed strings | 静态符号线索，未观察协议执行 |
| 缓存、队列和恢复入口 | 同一 Evidence：folderContentCache、uploadQueue、restore_upload_queue、fileProviderReconnectErrors、_uploadRetryCnt | 已定位相关名称，未完整恢复其实现 |
| 重试界面入口 | `ev_547397a6a56cbed0ee081aba20c9cf2bc3a76f25ea0abd68d0a4e1b00ef252da`：retryUploadsAction、retryUpload 等；`ev_3a765adee2d5c6d1fe8ba7bce84e408518adf582e0e4f13e6fb50f81105d60c9` 的入口伪代码仅转发到另一个函数 | 部分回答，不能判断重试算法正确与否 |
| 为什么用户感到慢 / 同步错误 | 尚无具体远端、失败日志、文件集合或同条件性能对照 | 未解决，不能把 File Provider 的存在当作慢的原因 |
| 独立实现的挂载可行性 | 本机 rclone NFS smoke：普通用户挂载、实际写入、底层远端读回、正常卸载均成功。`resvport` 选项导致 Operation not permitted，已排除 | 实际本机执行；完整三协议验收另见 validation JSON |

完整 REA Evidence 导出为 `docs/evidence/cloudmounter-rea.json`，原始采集包仅保留在本机，不纳入 Git 提交；其 SHA256 为 `4c10733f30281261ff286ceeb71f90382d7f7ebba0d1f52f1e301c73dc1a334d`。调查已关闭 native 会话。本项目代码、品牌图标和界面资源独立实现。

## 已采用的设计

SwiftUI 管理连接、Keychain 与状态；每个连接运行一份固定版本 rclone **serve nfs**；Swift 使用系统 `mount` 与正常 `diskutil unmount` 管理本机 NFS。VFS full 缓存位于 Application Support，每个 UUID 独立目录。退出先正常卸载，关闭新的客户端写入，再等待队列、缓存 Dirty 与后台任务全部排空后停止传输进程。

没有直接采用 `rclone nfsmount` 的生命周期：固定版本源码显示其 macOS 退出使用强制卸载，外部卸载回调也会关闭 VFS。独立 serve 使卸载后排空成为可控制的步骤。来源：[v1.75.2 nfsmount](https://github.com/rclone/rclone/blob/v1.75.2/cmd/nfsmount/nfsmount.go)、[v1.75.2 NFS 服务](https://github.com/rclone/rclone/blob/v1.75.2/cmd/serve/nfs/nfs.go)。本次保存的固定版本源码仅作证据，未改动引擎。

针对 WebDAV 大量小文件与 SFTP，先减少重复目录请求、复用后端连接、限制内存缓冲、允许并发写回，再提供直接批量复制路径。配置支持 2 / 4 / 8 个上传并发和 1 / 2 / 4 个读取流。没有启用降低变化检测准确度的 fast-fingerprint。直接批量复制需先确认 VFS 没有脏数据，并登记后台任务，防止退出时截断批量传输。

固定版本 WebDAV 源码的 `minSleep` 为 10 ms，所有请求共享同一个 pacer。基准显示 256 个 4 KiB 文件的直接批量上传约需 9.43 秒，因此将均衡模式的正常请求间隔改为 2 ms、高吞吐改为 1 ms、低内存保持 10 ms，并保留既有错误退避。此处针对独立引擎的实际瓶颈，不能据此推断 CloudMounter 使用相同实现。证据：[v1.75.2 WebDAV 源码](https://github.com/rclone/rclone/blob/v1.75.2/backend/webdav/webdav.go)、`docs/baseline-balanced.json`；调整后的结果见 validation JSON。

异常退出测试发现，通过 `RCLONE_CONFIG_*` 覆盖认证时，随机的 obscure 表示会改变 rclone 的文件系统配置哈希，进而改变缓存子目录。已改用私有、可 seek 且 unlink 后的标准输入描述符提供配置文件内容，使文件系统名称固定为连接 UUID；普通管道不适用，因为 rclone 的配置读取需要 seek。密码仍只在 Keychain 持久保存。证据：[v1.75.2 NewFs 配置哈希](https://github.com/rclone/rclone/blob/v1.75.2/fs/newfs.go)、[v1.75.2 配置文件读取](https://github.com/rclone/rclone/blob/v1.75.2/fs/config/configfile/configfile.go)。验收以停止自己创建的传输进程后重新连接、逐字节核对远端内容为准。

挂载仍存在的崩溃测试还定位到 Foundation 的默认文件 URL 构造会调用 `lstat`，在失去服务的 NFS 路径上阻塞。路径校验已指定目录类型，避免该查询。恢复时保持相同的 NFS 端口与磁盘文件句柄缓存，先让已有挂载重新得到服务。最终三协议检查验证了端口保持、脏缓存写回，以及通过原挂载读取服务重启后新建的远端文件；记录见 `docs/validation-balanced-quick.json`。

## 性能与可靠性的验收边界

本机测试采用独立实现的协议服务端、实际系统 NFS 和逐文件远端内容校验。性能数字只能说明该机器、该文件集合和本机回环条件。没有真实 WAN 延迟、服务器限流或 CloudMounter 同条件测量，不能给出软件间速度倍数。

VFS 队列不是应用编辑器的事务状态。`vfs/stats.inUse` 是 VFS 引用计数，不是打开文件数量，不能以它判断可退出。缓存上限与最低空闲空间是软目标。rclone 的 cache metadata 保存不是可证明的跨文件断电事务；损坏或缺失元数据会阻止本应用删除连接。参考：[固定版本 cache item](https://github.com/rclone/rclone/blob/v1.75.2/vfs/vfscache/item.go)、[RC 队列与统计](https://rclone.org/rc/#vfs-stats)。

NFS 没有客户端认证。回环绑定防止远程网络访问，但不隔离本机其他进程。多客户端写同一远端文件可能发生覆盖冲突；本版未提供跨客户端锁或条件写事务。参考：[官方 NFS 服务说明](https://rclone.org/commands/rclone_serve_nfs/)、[WebDAV 修改时间与哈希能力](https://rclone.org/webdav/#modification-times-and-hashes)。

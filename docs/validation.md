# CloudMount 0.1.1 本机验收

测试日期：2026-10-14。硬件为 MacBookPro18,3，ARM64，macOS 27.0.1。协议引擎固定为官方 rclone v1.75.2；WebDAV、FTP、SFTP 分别使用独立的 WsgiDAV / Cheroot、pyftpdlib、AsyncSSH 服务器。测试实际使用系统 NFS 挂载，并逐文件核对服务端内容。

## 性能

256 个 4 KiB 文件的 WebDAV 直接批量上传，在引擎默认 10 ms 请求间隔下为 **9.43 秒**；调整后均衡模式为 **2.61 秒**，高吞吐模式为 **1.60 秒**。前后记录分别为 [baseline-balanced.json](baseline-balanced.json)、[validation-balanced.json](validation-balanced.json) 和 [validation-throughput.json](validation-throughput.json)。批量上传计时包括等待真实后台任务成功以及目录刷新。

扩大到 4,096 个 4 KiB 文件后，高吞吐模式的结果如下。所有文件均逐一核对远端字节；两条上传路径使用各自独立的目标子目录。

| 协议 | 挂载目录保存返回 | 挂载目录远端全部写回 | 应用直接批量上传完成 | 目录首次列出 | 缓存目录列出 P95 |
|---|---:|---:|---:|---:|---:|
| WebDAV | 12.82 s | 15.70 s | 16.61 s | 1,622 ms | 41.13 ms |
| SFTP | 14.15 s | 16.24 s | 5.99 s | 1,346 ms | 27.17 ms |

原始记录：[validation-throughput-4096.json](validation-throughput-4096.json)。直接批量上传在这次 SFTP 测试中缩短了总耗时；WebDAV 的两条路径在此规模下接近，不能把“批量上传一定更快”作为结论。256 文件时 SFTP 的均衡和高吞吐批量上传时间均约 1.1 秒；提高并发没有在这个低延迟服务端上产生明显收益。

这些是本机回环的一次完整执行，目录暖访问为 20 次采样的 P95。大文件读取还逐次核对了 64 MiB 数据的 SHA256，暖读取包含系统页面缓存与 VFS 缓存。结果不能代表 WAN 延迟、真实服务端限流或 CloudMounter 的速度；未与 CloudMounter 做同条件对照。

## 最终故障与保存验收

31 项 Swift 单元测试通过。三协议完整检查覆盖真实挂载、错误凭据清理、未经认证的 RC 拒绝、Unicode 文件、大文件 SHA256、局部修改、重命名、删除、批量上传、断网待写保留、运行中会话接管、只读上传拒绝，以及文件占用时拒绝普通卸载。SFTP 额外验证错误主机密钥拒绝。

生命周期与文档保存的最终检查另存为 [validation-balanced-quick.json](validation-balanced-quick.json)，使用每协议 32 个小文件，额外覆盖：

- 临时文件原子替换已有文档，并核对远端内容。
- 在仍挂载时终止自己创建的传输进程，重新连接恢复落盘脏缓存。
- 保留原 NFS 端口，使内核已有挂载恢复服务。
- 从保留的挂载读取服务重启后新创建的远端文件，验证真正的文件访问路径。
- 正常卸载、排空缓存与后台任务，再停止进程。

原生界面验收使用无凭据的本机 WebDAV：创建连接、保存、挂载、确认批量上传、Finder 显示文件、独立核对上传文件字节和安全退出均已执行。临时连接与空凭据记录已清理，缓存和日志保留用于检查。

## 本机 OpenSSH 专项

0.1.1 增加系统 OpenSSH 模式。独立的公钥认证服务器与测试配置验证了 21 项检查，包括 Host / Include 的用户名、地址和端口解析、带空格与引号的 config 和密钥路径、真实 ProxyJump SFTP 目录读取、加密私钥通过独立 agent 认证、错误主机及客户端密钥的拒绝和具体错误诊断。ProxyJump 和特殊路径分别验证，未覆盖两者组合。

均衡模式保存和上传 4,096 个 4 KiB 文件，挂载目录保存返回为 **9.65 s**、远端全部写回为 **11.72 s**、直接批量上传完成为 **4.50 s**。在预检、真实 NFS 访问和并发传输期间，共 **1 条已认证 SSH 连接、1 次认证、5 个 SFTP 子系统通道**；服务器侧连接计数和 master PID 均保持一致。普通卸载并排空写回后，同一个 master 与已有 LocalForward 隧道仍可使用。原始记录：[validation-openssh-4096.json](validation-openssh-4096.json)。这些数值来自独立的回环测试；与此前内置 SFTP 的测试不是受控的性能对照。

另外只读验证了本机已有的 SSH 连接（别名已匿名化）：通过 rclone 外部 SSH 进行 SFTP 目录预检，系统 SSH 的调试日志确认 `mux_client_request_session`，master PID 保持不变。没有写远端文件，也没有将目录名、配置内容或凭据写入记录。验证元数据：[validation-local-ssh-alias.json](validation-local-ssh-alias.json)。

## 实际边界

断网时缓存已过期的目录查询及未缓存的读取仍可能等待服务器恢复。不同客户端对同一远端文件的并发修改没有版本锁；未验证完整磁盘断电事务。FTPS TLS、内置 SFTP 私钥口令组合与 Intel 运行行为尚未实际验收。OpenSSH 的跳板机认证与信任需提前配置，config / Include 外部修改不受应用身份锁保护。rclone NFS 服务仍标为实验性，数据端口没有本机多用户认证隔离；见 [官方 NFS 说明](https://rclone.org/commands/rclone_serve_nfs/)。

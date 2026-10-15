# CloudMount 0.2.0 本机验证记录

记录日期：2026-10-14，Apple Silicon，macOS 27.0.1。这是本机候选版本。离线文件层及主要功能已经实现，普通 Finder 徽标、大文件冷读和远端吞吐仍未全部满足验收，不能称为整个计划已通过。

## 实现与持久化

新连接默认使用 Go 持久离线引擎，系统 NFS 和原挂载路径不变。SQLite WAL/FULL 保存稳定文件 ID、目录、增量内容日志、下载范围、固定规则、远端基准、操作 ID 和依赖。前台数据、命名空间和队列持久提交后才确认保存；后台使用固定内容版本。已初始化连接可以断网启动，未知目录不会伪装为空目录。

递归固定及后续新增内容下载、按需分段读取、离线编辑／新建／重命名／删除、跨重启队列、暂停／继续／重试、确定性冲突副本、缓存保护、安全退出和旧连接迁移均已接入应用。固定、dirty、conflict、正在执行 I/O 的内容受保护。默认缓存目标 20 GiB、最低空闲空间 2 GiB；固定内容可超过目标。完整下载的已有文件才允许离线编辑。

WebDAV 优先使用强 ETag 和条件请求；FTP/FTPS、SFTP 使用固定 rclone 1.75.2 后端及有记录的兼容性修补。SFTP 上传采用临时文件和 POSIX 提交；普通文件重命名另用不替换目标的标准 RENAME，避免通用 Move 的覆盖或删除行为。FTP/SFTP 和不支持条件写入的 DAV 仍有检查与提交之间的竞争窗口；缺少可靠标记的大于 1 MiB 文件依靠大小、修改时间，不能检测全部同大小同时间修改。NFS 不提供 macOS Versions 历史版本能力。

OpenSSH 保留别名、Include、密钥、agent、ProxyJump、既有 master 和隧道。有效目标或身份改变时，旧队列持久暂停；恢复原设置并显式继续后才回放。重叠的配置检查只共享正在执行的 ssh -G；完成结果不缓存。主机密钥／认证错误仅依据实际退出结果分类，不输出原始诊断中的私有值。

## 自动化与真实协议证据

| 项目 | 结果与边界 |
| --- | --- |
| Swift | 61 项通过；核心与 UI 接口、迁移和身份字段回归，包含有门控本地 HTTP 的观察／变更／正常断开并发测试 |
| Go | 最终完整运行 420 个测试与子测试通过、5 项跳过；跳过项为四个仅供子进程调用的故障入口及可选 Python 协议入口 |
| Race / vet | Store、NFS 全套已有通过记录；新增 clean-read 定向 race、完整 remote race、SFTP 重命名实际原生／master 测试均通过；最终 vet 通过 |
| 真正断网与重启 | 三协议实际关闭 fixture，超过目录 TTL 后在原 NFS 路径读写并重新启动服务，联网后逐字节与目录结构核对；下表明确各场景是否包含三个阶段 |
| 真实进程崩溃 | [最终 18 项矩阵](validation-offline-faults.json)：三协议、六个上传边界全部通过；退出码 91，操作 ID 稳定，SQLite 完整，字节一致，无重复副本，正常清理。它不等同于硬件断电或全部 rename/delete 崩溃边界 |
| 空间与冲突 | 定向测试覆盖独立子固定、dirty/conflict/in-use 保护、空间预留、条件请求／弱版本哈希、远端目录新增、替换保存和响应丢失。未将系统盘实际填满 |
| TLS | 显式 FTPS 的私有 CA 控制和数据通道通过；未知 CA、主机名错误、过期证书均拒绝。隐式 FTPS、要求特定 TLS 数据会话复用的服务器未覆盖 |
| OpenSSH | 修复后的全新 256 文件运行完成 24 项检查。原大样本两批各 4,096 文件共 8,192 个远端文件逐字节一致，8,193 个操作均完成，但首次正常断开遇到后台读取忙碌错误；修复后已恢复原存储、并发读取状态并正常断开。未重跑修复后的完整 4,096 专项。 [最终专项](validation-openssh-offline.json)、[观察记录](validation-openssh-offline-256-observed.json)；原始超时和忙碌失败记录均保留 |

故障矩阵服务 SHA256：`9f76b410b2cd00a027fffb982c74889ba2753cc9230e1a348e20b179b37e8db4`。最终包的源码输入、签名后四个可执行文件以及未签名服务 SHA256 见随包 build-manifest.json。原始日志在工作区 .test-work，随包证据不携带测试私钥或令牌。

网络矩阵运行之后还修复了 Swift 宿主的一处正常断开与后台状态观察并发问题。文件服务 SHA256 没有改变；最终宿主另经过完整 Swift 测试、全新 256 文件 OpenSSH 全流程，以及原 8,192 文件存储的实际恢复／并发状态读取／正常断开复验。未将之前的九组网络矩阵改写为修复后重新执行。

## 性能比较

同一台 Mac、真实系统 NFS、4,096 个 4 KiB 文件、预先准备相同索引内容、逐文件 open/write/fsync/close；目录 TTL 均为 30 秒。冷读为预存远端 64 MiB 文件，暖读含系统缓存。每次运行保留起止系统 load；机器仍有其他应用运行，不是独占实验环境。旧引擎采用相同客户端操作复测，原始早期结果也保留。

| 指标 | 0.1.1 复测 | 0.2 最终 WebDAV |
| --- | ---: | ---: |
| 小文件本地持久保存 | 16.907 s | 7.569 s |
| 保存开始至远端提交核验完成 | 19.582 s | 67.348 s |
| 已缓存目录 P95 | 35.672 ms | 在线／离线／恢复：11.803 / 12.210 / 35.089 ms |
| 64 MiB 远端冷读 | 119.515 MiB/s | 72.851 MiB/s |
| 服务峰值 RSS | 205,920 KiB | 55,936 KiB |

WebDAV 本地保存耗时变化 -55.2%，该场景三阶段缓存目录达到 P95 ≤50 ms。SFTP 恢复阶段缓存目录 P95 为 136.882 ms，未达到 50 ms 门槛。WebDAV 冷读吞吐变化 -39.0%，仍未达到“最多回退 10%”门槛；远端提交总耗时也明显增加。已经采用前台提交优先、后台事务合并、内存传输进度、批量 LRU 和 clean-read 跳过空日志查询等调优，仍不能宣称极致性能已实现。

比较证据：[旧版原始性能](validation-throughput-webdav-4096-durable-save-performance-only-delay-0ms.json)、[旧版观察](validation-legacy-webdav-0.2-comparison.json)、[新版完整三阶段](validation-offline-webdav-final-0.2-webdav.json)。各版本完整流程范围不同，协议请求总量不直接计算减少百分比。404/412 等计数包含探测、创建前检查和测试拒绝，不能直接当作用户同步失败。

| 场景 | 小文件数 | 实际功能核验范围 | 本地保存 | 保存到远端完成 | 缓存目录最大 P95 |
| --- | ---: | --- | ---: | ---: | ---: |
| [webdav-final](validation-offline-webdav-final-0.2-webdav.json) | 4,096 | 在线、断网重启、恢复，流程通过 | 7.569 s | 67.348 s | 35.089 ms |
| [webdav-20ms](validation-offline-webdav-20ms-0.2-webdav.json) | 4,096 | 在线内容核验，流程通过 | 7.037 s | 126.439 s | 11.515 ms |
| [webdav-80ms](validation-offline-webdav-80ms-0.2-webdav.json) | 4,096 | 在线内容核验，流程通过 | 7.055 s | 348.060 s | 11.022 ms |
| [webdav-rate4096](validation-offline-webdav-rate4096-0.2-webdav.json) | 128 | 在线、断网重启、恢复，流程通过 | 0.205 s | 7.221 s | 0.448 ms |
| [webdav-unconditional](validation-offline-webdav-unconditional-0.2-webdav.json) | 128 | 在线、断网重启、恢复，流程通过 | 0.144 s | 3.890 s | 0.381 ms |
| [sftp-final](validation-offline-sftp-final-0.2-sftp.json) | 4,096 | 在线、断网重启、恢复，流程通过 | 7.078 s | 401.983 s | 136.882 ms |
| [sftp-20ms](validation-offline-sftp-20ms-0.2-sftp.json) | 512 | 在线、断网重启、恢复，流程通过 | 0.716 s | 30.104 s | 1.797 ms |
| [sftp-80ms](validation-offline-sftp-80ms-0.2-sftp.json) | 512 | 在线、断网重启、恢复，流程通过 | 2.702 s | 101.330 s | 7.062 ms |
| [ftp-final](validation-offline-ftp-final-0.2-ftp.json) | 128 | 在线、断网重启、恢复，流程通过 | 0.235 s | 4.615 s | 0.509 ms |

20/80 ms 表示服务器每 HTTP 请求／FTP 命令／SFTP 文件操作钩子的延迟，不是真实网络 TCP RTT。4,096 KiB/s 限速按每次传输计算，不是全连接总带宽。WebDAV 两个延迟大样本只执行在线性能流程，三阶段断网／重启由其他行验证。SFTP 两个延迟样本为 512 文件，不能冒充 4,096 文件结果。

弱版本大文件先按需提供范围；范围覆盖全文件后，再以一次连续远端流建立完整离线副本，避免把不同请求组成的范围直接宣称为完整副本。SFTP、FTP 以及缺少强 ETag 的 WebDAV 都可能走此路径，64 MiB 首次顺序读取可能传输约 128 MiB；这已在 SFTP 延迟场景的字节计数中出现。它增加冷读成本，仍需调优；固定操作会直接使用连续流。单个远端流也不等于服务器快照。

SFTP 80 ms、最终 FTP 与旧版 80 ms 复测期间并行运行了最终 Go／故障／OpenSSH 功能检查及发布编译；对应 JSON 记录并行范围。零延迟和 20 ms 的独立测量已先结束。并行场景只作为功能、恢复和注入延迟记录，不用于精确计算性能回退百分比。

新版 WebDAV 80 ms 首轮在 180 秒窗口结束时仍有队列，保留 [原始失败](validation-offline-webdav-80ms-0.2-webdav-initial-failure.json)。最终 600 秒功能窗口下完整核验用时约 348 秒；它不是性能门槛通过。旧版 80 ms 首轮在早期远端删除断言失败，未取得后续性能指标；保留 [失败观察](validation-legacy-webdav-80ms-initial-failure.json)。修正等待异步删除的核验方式后的复测另存 [当前观察](validation-legacy-webdav-80ms.json)，不能将首轮失败改写为通过。OpenSSH 4,096 文件两轮在原 120 秒窗口超时，记录见 [初次](validation-openssh-offline-4096-initial-failure.json) 和 [并发检查调整后](validation-openssh-offline-4096-coalesced-deadline.json)。功能窗口放宽与降低重复验证 I/O 不等于远端吞吐验收通过。

OpenSSH 原大样本两批 4,096 文件的运行总时长 977.747 秒，结束于正常断开的忙碌错误；逐批计时未在失败前写出，不能补造。原 8,192 文件已经独立核对，见 [批量字节证据](validation-openssh-offline-4096-bulk.json)；[原始失败](validation-openssh-offline-4096-busy-failure.json) 与 [原存储正常断开复验](validation-openssh-bulk-disconnect-repair-0.2.json) 均保留。修复后的全新 256 文件专项本地保存 0.314 秒、保存到远端完成 6.758 秒、批量导入到远端完成 6.589 秒。它不能代替 4,096 文件的完整重跑或吞吐验收。

原生 SFTP 的 4,096 文件首轮也在 180 秒核验窗口结束时仍有待同步队列，[原始失败](validation-offline-sftp-final-0.2-sftp-initial-failure.json) 保留。后续扩大到 600 秒只用于完成字节和恢复验证，不能将首轮超时改称性能通过。首轮快照保留过 `list: remote entry does not exist` 的后台诊断，队列错误与冲突计数为零；它仍是需要进一步定位的状态信息，不能从记录中删除。

## 实际界面

使用独立 DEBUG 宿主和 SFTP fixture，保留正在运行的 0.1.1 MSTE 生产连接。详见 [界面 JSON](validation-ui-0.2.json) 与 [Finder 调查](finder-validation.md)。

- Finder 四项右键菜单可见，实际点击“使离线可用”后完成递归固定。
- Open/Save 面板的就绪、冲突徽标可见；普通 Finder 窗口徽标仍未通过。本机 ad hoc 扩展已实际加载，未观察到可归因于签名的拒绝；其他扩展重叠仅是未证实的候选原因。
- TextEdit 在线保存、断网连续替换保存、应用与服务退出、断网重启、原路径读取最终内容、联网自动回传通过；最终待同步和冲突均为零。
- 登录启动实际开启、关闭并等待系统注销，退出和重启后仍为关闭；下一次真实系统登录未测试。
- 通知系统授权与应用偏好经过实际切换并恢复关闭；批次横幅／通知中心展示未验证。

未禁用其他应用扩展或重启 Finder。后续 quit/login 状态保护与断开页面文案已经编译并经过相关接口回归，不能替代下一次系统登录等真实界面验收。

## 交付、迁移与剩余项

DMG 和 ZIP 包含应用、迁移说明、验证记录、构建清单和第三方许可证。构建前后核对输入；打包时再核对源码及四个可执行文件，拒绝源码或二进制漂移。安装包实际挂载／内容／签名验证另有交付记录。

本机包为 arm64、ad hoc 签名、未公证。普通 Finder 徽标、冷读性能门槛、SFTP 恢复时目录 P95、远端吞吐、可见批次通知及下一次系统登录仍是明确的验收项。官方 rclone 所报精确 Go 运行时来源尚未完成上游 tag 核验，见 [第三方来源边界](third-party-licenses.md)。未验证 amd64。

更新步骤见 [迁移说明](migration-0.2.md)。旧连接必须安全卸载、排空旧脏缓存并首次联网初始化；保留旧缓存、连接 UUID 和 Finder 路径。本次交付不会覆盖正在使用的旧应用或迁移生产连接。

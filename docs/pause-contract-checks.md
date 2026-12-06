# Harborleaf 暂停保存回归检查

本检查把两个 SFTP 暂停状态的实际 NFS 写入结果，与同一时刻 `/v1/status` 经 Swift 解码后得到的文案和操作对照。当前两种状态的明确保存承诺与写入结果一致。身份保护文案仍未达到路线图要求的明确程度。纯展示判断搬到 `HarborleafCore`，文案、按钮动作和 Go 写入规则沿用原实现。

## 展示清点

“纯”表示相同状态和语言得到相同结果。`L()` 读取当前语言偏好，检查进程以临时偏好分别执行中文和英文。

| 位置 | 用户看到或能做什么 | 判断位置与检查范围 |
| --- | --- | --- |
| Swift 状态模型 | `MountPhase.title` 和 `MountSnapshot.statusTitle` 生成连接、暂停、离线、失败、重试和核验短标题。 | 纯。两种真实状态和矩阵均检查，覆盖侧栏、详情标题区、菜单栏和 Finder 共用的短标题。[Models.swift](../Sources/HarborleafCore/Models.swift#L125) [statusTitle](../Sources/HarborleafCore/Models.swift#L253) |
| 主窗口和侧栏 | `MainView` 工具栏和 `ConnectionActions` 决定打开、连接、推出、上传、刷新、编辑等操作。 `ConnectionRow` 用短标题及颜色。侧栏底部汇总排队和需处理量。 | 状态标题、语义色、需处理量、上传和重试的状态条件已检查。会话、存储、忙碌、编辑器约束和菜单实际可点性留在视图与模型。[工具栏](../Sources/Harborleaf/MainViews.swift#L24) [侧栏及菜单](../Sources/Harborleaf/MainViews.swift#L137) [操作条件](../Sources/Harborleaf/AppModel.swift#L197) |
| 连接详情状态卡 | 原先内嵌的 `step` 和 `look` 决定主标题、说明、图标、颜色和主按钮。 | 纯判断现为 `step` / `card`。两种真实状态和矩阵均检查。按钮调用及忙碌时禁用仍在视图中。[ConnectionDetail.swift](../Sources/Harborleaf/ConnectionDetail.swift#L89) [ConnectionPresentation.swift](../Sources/HarborleafCore/ConnectionPresentation.swift#L31) |
| 连接详情补充说明 | `statusMessages` 和 `connectivityMessage` 渲染身份、手动暂停、离线、旧引擎错误，以及保存失败、冲突、空间不足、迁移和恢复结果的横幅。 | 身份横幅、主动暂停和离线横幅的判定及文案已检查。其余横幅的呈现、按钮和通知来自 SwiftUI 分支或操作结果，已清点。[详情补充说明](../Sources/Harborleaf/ConnectionDetail.swift#L140) |
| 连接详情队列 | 显示等待、上传和需处理数字，分状态显示传输明细、进度、完整缓存标记、原因码，提供重试与上传。老版本保留单独的队列表格。 | 纯 `transferLabel` 和上传、重试的状态条件已查。排序、空队列、100 条上限、旧队列、进度条和具体文件诊断仍在视图。[指标和队列](../Sources/Harborleaf/ConnectionDetail.swift#L208) [传输事实](../Sources/Harborleaf/ConnectionDetail.swift#L299) [诊断文案](../Sources/HarborleafCore/ConnectionDiagnosis.swift) |
| 连接详情离线区 | 下载完成数、等待原因、缺失路径、暂停或继续、非条件写的协议说明，以及挂载信息。 | 纯 `pinLabel`、暂停开关的标签与动作已查。缺失清单、进度图标、协议说明和设置折叠属于视图。[离线区](../Sources/Harborleaf/ConnectionDetail.swift#L383) [连接信息](../Sources/Harborleaf/ConnectionDetail.swift#L447) |
| 恢复面板及冲突卡 | 标题、说明、图标、颜色。恢复清单、重新检查、核对目录、导出，冲突两个版本、可选动作和覆盖前确认。 | 纯标题、图标、语义色和身份说明已查。恢复面板分支和动作依赖 SwiftUI 与实际服务，未执行。`ConflictApproval.keepLocalBlockedReason`、批量审批及版本对照是另一组既有纯规则或视图分支，未纳入本次矩阵。[RecoveryPanel.swift](../Sources/Harborleaf/RecoveryPanel.swift#L18) [冲突卡](../Sources/Harborleaf/RecoveryPanel.swift#L231) [ConflictApproval](../Sources/HarborleafCore/ConflictAdvisor.swift#L815) |
| 设计系统 | `Theme.color` 把阶段或快照渲染为强调色、次要色、橙、红。 | 纯语义颜色输入和优先级已查。实际 SwiftUI 颜色、布局和暗色外观未渲染。[DesignSystem.swift](../Sources/Harborleaf/DesignSystem.swift#L14) |
| Finder 宿主及扩展 | `FinderState.make` 过滤已挂载的 v2 根目录，`rolledUp` 汇总目录徽标，`summary` 组装连接状态短句。`FinderSnapshot.statusLine` 和 `FinderBadge.label` 生成选中项的状态文字。扩展按选择、根目录和快照新鲜度显示菜单及操作，`BadgeImages` 决定实际徽标颜色。 | 纯根目录摘要、单选状态行和六种徽标文字已查。宿主过滤和徽标汇总已静态清点，App Group 发布、FinderSync 菜单启用态、徽标渲染和操作回执未跑。[FinderBridge](../Sources/Harborleaf/FinderBridge.swift#L26) [FinderSnapshot](../Sources/HarborleafFinder/FinderSnapshot.swift#L74) [菜单](../Sources/HarborleafFinder/HarborleafFinderSync.swift#L68) [操作名](../Sources/HarborleafFinder/FinderCommand.swift#L7) [徽标颜色](../Sources/HarborleafFinder/BadgeImages.swift#L6) |
| macOS 菜单栏 | 快照摘要、等待和上传量、需处理量、恢复或冲突入口。连接、打开和推出按钮与忙碌状态及宿主状态联动。 | 纯摘要、恢复入口已查。菜单呈现、连接按钮、应用级忙碌和 Finder 操作报错仍由视图及模型处理。[HarborleafApp.swift](../Sources/Harborleaf/HarborleafApp.swift#L132) [菜单连接行](../Sources/Harborleaf/HarborleafApp.swift#L190) |
| macOS 通知和操作反馈 | `reportBatch` 生成需处理、同步完成、下载完成。 `perform`、自动重连、Finder 回执、退出或推出流程另外生成忙碌和错误提示。 | 纯需处理原因和措辞已查。跨快照完成判断、30 秒去重、投递、操作错误和推出结果属于有状态入口，本轮只读代码。[通知](../Sources/Harborleaf/AppModel.swift#L854) [投递](../Sources/Harborleaf/AppSettings.swift#L134) [操作反馈](../Sources/Harborleaf/AppModel.swift#L521) |
| 断开及启动诊断 | 引擎把启动失败或断开结果写成快照消息。详情失败卡和日志页读取启动原因。 | Swift 断开消息的生成已查，详情卡只在失败分支消费 `snapshot.message`。日志界面、真实退出和完整会话流程未跑。[断开快照](../Sources/HarborleafCore/MountEngine.swift#L389) [失败卡](../Sources/HarborleafCore/ConnectionPresentation.swift#L54) [日志诊断](../Sources/Harborleaf/MainViews.swift#L338) |
| Linux GTK | `_display_snapshot` 生成状态标题、指标、恢复和暂停按钮及传输标签，`_redraw_status` 触发渲染，`_show_files` 映射文件徽标，`_notify` 生成通知。 | 仅定位源码。[GTK 状态](../LinuxGUI/harborleaf_gui/app.py#L318) [刷新](../LinuxGUI/harborleaf_gui/app.py#L455) [通知及文件徽标](../LinuxGUI/harborleaf_gui/app.py#L528) |

`OfflineStatus.snapshot` 是展示前的 wire 映射。它优先采用服务的 `transferPresentation`，同时保留未过滤队列是否仍有本地修改。CLI 和监听接口传输结构化字段供调用者使用。 [Swift 解码](../Sources/HarborleafCore/OfflineStatus.swift) [状态入口](../Sources/HarborleafCore/MountEngine.swift#L679) [CLI 集成 DTO](../Sources/HarborleafCore/FileIntegration.swift#L105)

## 规则与出处

| 情况 | 要求和本次断言 | 出处 |
| --- | --- | --- |
| 已保存，等待上传、重试或收据 | 等待上传时说明修改在本机，自动重试和核验用进度文字。两者单独在进行时，v2 不增加需处理数、不生成故障通知。进度归零后回到就绪。旧 v1 缺少 `needsAttention` 时保留用 `errors` 推导的兼容规则。 | [路线图表第 1 行](../ROADMAP.md#L19) [服务队列契约](offline-service-contract.md#L47) |
| 固定下载未完成 | 区分已准备与缺失量，按在线、主动暂停、空间或身份阻止说明等待原因。缺失路径在详情可展开，完整项目可读。矩阵检查数字和原因。真实暂停用例检查完整文件仍可读。 | [路线图表第 2 行](../ROADMAP.md#L20) [完整缓存与缺失项](offline-service-contract.md#L41) |
| 主动暂停 | 可写的已挂载 v2 连接可以继续原位保存和新建，修改留在本地队列。卡片或补充横幅说「仍可打开和保存」，卡片主操作为继续同步。只读连接只显示只读说明。 | [路线图表第 3 行](../ROADMAP.md#L21) [NFS 持久化边界](offline-service-contract.md#L13) |
| SSH 目标变化 | 缓存仍可读，引擎拒绝写入并保留旧队列。同时为真的 `identityBlocked` 和 `paused` 必须导向身份恢复入口。受测位置均禁止明确的原位保存承诺。严格模式另核路线图要求的「暂时无法原位保存」。 | [路线图表第 4 行](../ROADMAP.md#L22) [共享目录恢复](offline-service-contract.md#L15) |
| 双端冲突 | 保留两份可恢复的内容，卡片说「等你选择」并给入口。路线图还要求原路径与副本、时间与大小、覆盖前的影响说明。矩阵检查卡片和传输标签，冲突按钮和双版本交互已清点。 | [路线图表第 5 行](../ROADMAP.md#L23) [冲突对象字段](offline-service-contract.md#L61) |
| 空间不足或本机保存失败 | 空间不足是暂停下载，可测时显示缺少量并提供释放空间入口。实际保存失败优先用红色，指出失败和可行的另存或腾空间动作。错误时间、文件名和原因独立于空间标志。 | [路线图表第 6 行](../ROADMAP.md#L24) [空间与保存失败字段](offline-service-contract.md#L56) |
| 同一语义状态跨视图一致 | 比较短标题与详情的类别。冲突/空间/卡住均归「需处理」，上传/重试/核验均归「同步中」。详情在操作中临时显示进度属已有覆盖。已知的版本和队列差异记录到 `matrix.json`，新出现的类别差异会失败。 | [路线图实现要求](../ROADMAP.md#L26) [短标题](../Sources/HarborleafCore/Models.swift#L253) [详情优先级](../Sources/HarborleafCore/ConnectionPresentation.swift#L31) |

## 真实服务和矩阵

- `user-paused` 调用真实控制接口的 `pause`。状态为 `paused=true, identityBlocked=false, online=true`。完整文件覆写和新建都完成，重读得到新字节，服务报告有两项待上传，两个操作都尚未写到 SFTP。界面为「同步已暂停」，说明「已下载的文件仍可打开和保存，修改会在继续同步后上传。」，主按钮为「继续同步」。
- `identity-blocked` 改写测试私有的 OpenSSH 别名端口，并关闭原 fixture，让仍在运行的服务重新解析 SSH 目标。状态为 `paused=true, identityBlocked=true, online=false`。两项写操作均返回 NFS 的 `NFS3ERR_ACCES`，重读原字节成功，找不到新文件。界面为「同步暂停了」，说明「这次连到的服务器地址和上次不一样。已下载的文件仍可打开，新的修改暂时不会上传。」，主按钮为「查看怎么恢复」。恢复页同样说新修改暂时不会上传。这容易被读成已经存下并等待上传，英文恢复页直接说 “New changes will wait to upload.”。[现有文案](../Sources/HarborleafCore/ConnectionPresentation.swift#L65) [英文恢复说明](../Sources/HarborleafCore/EnglishStrings.swift#L485)
- 测试将同一服务进程的原始响应保存为 `status-before.json` 和 `status.json`，分开记录 `nfs.json`、`presentation.json`、`remote.json`。用户态 NFS 客户端向真实导出发送 `LOOKUP`、原句柄 `WRITE FILE_SYNC`、`CREATE`，随后重读。Swift 使用实际 `JSONDecoder`、`OfflineStatus.snapshot`、本地化和展示函数。挂载阶段由宿主提供，本测试传入 `.mounted`，因为真实 NFS 导出已可读且这个字段不在服务回包里。[测试入口](../scripts/validate-pause-contract.py) [NFS 探针](../Tests/PauseContract/nfs.go) [Swift 对照](../Tests/PauseContract/main.swift)
- 主矩阵为六个 `phase`（`disconnected`、`connecting`、`mounted`、`draining`、`recovering`、`failed`），`engineVersion` 为 1、2，`needsAttention` 为缺省、0、1。13 个二值维度是 `online`、`paused`、`identityBlocked`、`profile.readOnly`、`busy`、`outOfSpace` 开关，`lastSaveFailedAt` 缺省或时间、`queued` 0/2、`uploading` 0/3、`conflicts` 和 `errors` 0/1、`retrying` 和 `verifying` 缺省或 1。共 `6 × 2 × 3 × 2¹³ = 294,912` 个输入组合，每种语言均执行。包括不会同时出现在目前 wire 上的组合，用来核对优先级。
- 每种语言另有 117 项定向断言，含无快照、忙碌标签、连接许可及重连、旧引擎报错、`retrying` 和 `verifying` 显式为 0、传输明细状态/进度/重试时间、固定下载 0/8/10 与四个等待标志、空间差额缺省/0/正数、失败原因和文件路径、隐藏队列标志、旧队列、SSH 与其他身份恢复措辞，以及 Finder 文件徽标和单选状态。可读文件和回包来源由真实测试单独验证。[Swift 矩阵](../Tests/PauseContract/Matrix.swift)
- 默认矩阵记录两个标题分类差异。v2 普通上传时短标题仍为「已连接」，详情为「正在上传」。v1 合成状态中的短标题可以显示暂停或重试、核验，详情会先遇到旧引擎的就绪分支。这些既有差异和身份文案、断开消息在 `--strict` 模式使检查返回非零。

## 空间不足与断开消息

构造 `outOfSpace=true`、没有任何本地修改且队列为空的快照时，`hasLocalChanges=false`、`hasPendingWrites=true`。断开路径因此生成「已断开；待同步数据保存在离线存储，下次连接继续同步」。本例没有待同步内容，消息的断言不成立。路线图已经把空间不足计入保护条件和复用该条件写用户文案列为两个不同的用途，所以这句属于已知遗留。当前详情的已断开卡片显示连接提示。 [路线图原记录](../ROADMAP.md#L13) [状态属性](../Sources/HarborleafCore/Models.swift#L249) [断开路径](../Sources/HarborleafCore/MountEngine.swift#L403) [详情未连接分支](../Sources/HarborleafCore/ConnectionPresentation.swift#L60)

## 重跑与 CI

在项目根目录运行。端到端需要 Swift 6、Go（版本见 `Engine/go.mod`）、C 工具链、`uv`、`/usr/bin/ssh`，以及绑定本机回环 TCP 端口的权限。没有内核挂载、管理员权限、现有连接、应用数据访问或外部服务依赖。Go 和 Swift 可以用 `HARBORLEAF_GO` 与 `HARBORLEAF_SWIFTC` 指定路径。

```sh
uv sync --locked
uv run --locked python scripts/validate-pause-contract.py
uv run --locked python scripts/validate-pause-contract.py --e2e-only
uv run --locked python scripts/validate-pause-contract.py --matrix-only
uv run --locked python scripts/validate-pause-contract.py --mutations
uv run --locked python scripts/validate-pause-contract.py --matrix-only --strict
```

脚本打印 `.test-work/pause-contract/run-*/` 的证据目录。`--mutations` 在一次性源代码和构建目录中分别让主动暂停覆盖身份暂停、让 Go `editable()` 放行身份阻断写入。前者需让原始真实回包的文案对照和 Swift 矩阵都退出 1，后者需让真实 NFS 对照退出 1。保留状态、操作结果和失败日志，自动清理植入缺陷的源代码和可执行文件。

可加进 CI。仓库现有 macOS candidate 任务同时具备 Swift、Go、uv 和 SFTP fixture 前提，可直接加默认检查命令。Linux 有 Swift 6 时也可运行，本次用 Linux Swift 6.0.3 和 Go 1.26.0 验证。CI 归档可选择 `matrix.json` 和两个用例的状态/NFS/文案 JSON。此次未改 CI 配置。Mac 的 Finder、SwiftUI 窗口、系统通知和内核 NFS 没有在此次环境执行。[现有 CI](../.github/workflows/harborleaf.yml#L12)

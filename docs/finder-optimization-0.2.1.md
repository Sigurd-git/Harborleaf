# CloudMount 0.2.1 SwiftUI / Finder 独立修复

> 交付策略更新：用户随后选择统一永久删除，build 5 已停用新建 CloudMount 回收记录。本文回收站描述保留为历史调查与迁移依据，当前入口、行为和验收以 [永久删除记录](permanent-delete-0.2.1.md) 为准。


2026-10-14。已直接修改共享工作区，未提交、还原其他文件、安装应用、启动验证宿主、改变扩展设置、重启 Finder 或访问生产 MSTE。此记录补充 `finder-validation.md`，不覆盖原有现场结论。主代理负责实际 GUI 验收、Go 接线和最终安装。

## 已写入的修改

| 路径 | 行为和原因 |
| --- | --- |
| `Sources/CloudMount/MainViews.swift` | 详情页使用可用窗口宽度约束竖向 ScrollView 内容，保留最多 1200 pt 内容宽度及 30 pt 边距；长灰色/橙色说明、错误、路径使用无限行数、受限宽度及完整垂直高度，可选择复制。配置 Grid 换为受宽度约束的标签/值行，避免长路径决定整个滚动内容的理想宽度。离线按钮使用 ViewThatFits，较窄区域将暂停按钮放到下一行。提示 Finder 文件/目录右键的三操作。 |
| `Sources/CloudMount/FinderBridge.swift` | 发布前词法规范化 roots 和相对 badge 路径，拒绝相对/根目录 `/`/NUL/越界/未知状态；保留真实路径字符，包括空格、Unicode、百分号，不进行 symlink 解析或挂载 I/O。稳定排序 JSON Data；移除 synchronize；共享值丢失或被改写时即使引擎状态未变也重新发布。命令只接受规范绝对路径、1–256 项、pin/unpin/evict/sync/trash 五个 action、正确 UUID 文件名；过滤无效文件后才取前 32 个，避免无效旧文件阻塞有效命令；读前过滤 symlink 和超大文件。增加可注入 preferences/container 的内部初始化，测试使用独立临时 suite。 |
| `Sources/CloudMountFinder/FinderSnapshot.swift` | 与宿主相同的 root 边界，拒绝 filesystem-wide `/`；选区及徽标只接受本机 file URL（含 localhost），拒绝带其他 host 的 file URL；保留文件/目录/root 多选过滤和规范化。 |
| `Sources/CloudMountFinder/CloudMountFinderSync.swift` | 菜单创建时读取最新快照，绑定当时实际选区；显式关闭 responder 自动 enable，按消费者 256 项限制设置 enabled；点击后再次校验当前 roots。移除刷新时对整个 badge 字典主动 setBadge 的策略，初次设置只从真实 requestBadgeIdentifier 进入，随后只更新曾请求的原始 URL；root 移除时先清图标，再撤目录注册；root 外回调不写徽标。 |
| `Sources/CloudMountFinder/FinderCommand.swift` | 队列 writer 保留 0700/0600、临时文件、fsync 和 renameat；增加规范路径与 1–256 项限制，对齐宿主消费能力。 |
| `Tests/CloudMountFinderChecks/*` | 新增跨宿主/扩展真实 JSON fixture 测试、隔离 preferences 发布/丢失恢复/撤权测试、无效文件不阻塞命令测试、结果先写后删测试、路径/多选/五操作/权限测试；直接编译执行，无需扩大 Package targets。 |

原 Finder/UI 修复未更改生命周期、脏缓存或持久队列的清理/保护决策。后续已按新增授权接入命名 export 与独立离线并发预算，并增加 `trash` action，见下文。未改 AppModel、回收站列表或实际执行 UI。Swift 宿主和 Finder 扩展独立编译；当前构建脚本只收集 Finder 目录内源码，因此暂保留各自词法规范化，通过跨进程格式 fixture 测试约束一致性，不要求主代理修改构建脚本。

## 诊断证据与限制

1. 修复前 `FinderBridge.publish` 直接拼接 `mountPath + "/" + relative`，对尾斜线、`.`、路径边界及非法状态没有发布侧过滤。扩展已有规范化，但宿主发布并不遵循同一规则。已使两侧一致；没有证明普通 Finder 的现有挂载路径存在这种偏差。
2. 修复前 `reloadSnapshot` 在所有共享 badges 上主动调用 setBadgeIdentifier，也用新建的 URL 清徽标。Xcode SDK `FinderSync.h` 明确要求初次设置来自 requestBadgeIdentifier，更新只作用于已经接收过徽标的项目。已遵循要求，更新保留 Finder 给出的 URL。Apple 文档：[setBadgeIdentifier](https://developer.apple.com/documentation/findersync/fifindersynccontroller/setbadgeidentifier%28_%3Afor%3A%29)。
3. Timer 仍为 common run loop 2 秒读取；不枚举目录、不 stat、无网络请求、不变更 directoryURLs 来强迫刷新。菜单调用可刷新快照，badge callback 本身只查询内存。注册成功或 `badgeApplied` 日志都不是可见图标成功证据。
4. 主代理最新现场日志确认普通 Finder 在 18:46:44 收到 beginObserving，但没有 requestBadge，六个测试文件仍无徽标；此前“没有 beginObserving”的结论已撤回。观察已开始，不能把失败直接归为无观察权限。当前源码仍无法确定外部扩展覆盖、Finder 的 badge 请求路由或缓存状态；此前 Open/Save 图标可见的对照需按 session、PID 和时间对齐。Apple DTS 对共享观察范围的限制说明：[FinderSync 讨论](https://developer.apple.com/forums/thread/756711)。不要禁用其他扩展来替代定位。
5. 主应用消费链为 AppModel.collectSnapshots → publish → commands → consumeFinderCommands → performPathAction → MountEngine.pin/unpin/evict/refresh → Go action。消费端继续按当前 mountPath 和 mounted/v2 状态验证。词法验证不代替引擎虚拟文件系统中的 symlink/移动校验；未扩大授权到这些模块。

最小回调诊断可在主代理重载自有扩展前启动：

```bash
/usr/bin/log stream --style json --level info --predicate 'subsystem == "com.sigurd.cloudmount.finder" AND category == "FinderSync"'
```

新日志公开 event/session/pathCount/roots/requested，保留具体 paths/detail 为 private；PID 和时间由系统日志提供。按一次新窗口或新子目录动作保存日志，核对 `init → directoryURLs → beginObserving → requestBadge → badgeApplied`，Open/Save 使用独立 session 比较。`requestBadge` 现在在回调入口记录；若随后出现 `requestBadgeIgnored`，说明收到回调但文件 URL/当前 root 未匹配，不能误判为无回调。无 requestBadge 与收到 badgeApplied 但图标不可见是不同故障层。需要完整路径对应时使用原独立 probe 的真实事件报告，不开启生产日志的全局私有路径显示。日志也不能证明当前目录没有其他观察者。

针对最新 beginObserving 有、requestBadge 无的现场，下一步在同一隔离 root 用 Open/Save 面板显示相同六个文件，按各进程 session/PID 对比；之后在新建直接子目录中使用新的文件名和对应快照测试，或使用不经过 `/tmp` symlink 的 home 下独立本地测试目录。核对自有 probe 与正式扩展是否同时注册同一 root，避免自有实例重叠；不扩大到 `/`、用户主目录或其他扩展范围。requestBadge 已在入口记录，因此没有入口日志不能归因于后续路径过滤或图像生成。若 Open/Save 有请求而普通 Finder 无请求，保留该平台差异证据，必要时在独立账户/VM 复验；不在 beginObserving 对未请求项目强行 setBadge 来替代真实回调验收。

### 18:53–18:54 EDT 第三方范围只读侧查

未控制系统 UI、操作强制退出窗口、禁用扩展、附加调试器或执行第三方目标代码。使用 pluginkit/ps/plutil/log 的只读查询及 REA 静态分析已安装 arm64 二进制；本轮没有重新编译 CloudMount。`pluginkit -m -A -D -v -p com.apple.FinderSync` 的 8 条记录中，Box 2.55.132、iRightMenu Pro 1.4.7、WeType 2.2.3、自有 v02 probe 0.2.0 为 `+`；正式 CloudMount 0.2.0 无前缀；CloudMounter、Google Drive、Baidu 为 `-`。前三个第三方扩展进程在读数时均运行。这些注册/进程信息单独不能证明观察范围或 badge 路由归属。

- iRightMenu Pro：`/Applications/iRightMenu Pro.app/Contents/PlugIns/iRightMenu Plugin.appex/Contents/MacOS/iRightMenu Plugin`，SHA-256 `c233ae1afc1b6001ff4b6a71d34ca5f746cee12426604355b35dd62cfed7bfa2`。ObjC init `0x1000197d0` 转入 `0x100018b00`；初始化枚举 mountedVolumeURLs，随后在 `0x100019460` / `0x100019464` 以 Swift 小字符串 `0x2f` / `0xe100000000000000` 构造 `/`，`0x100019468` 调用 URL(fileURLWithPath:)；调用 URL Set 插入辅助函数 `0x100020894`，并对 defaultController 执行 setDirectoryURLs。完整初始化静态证据 `ev_052de9f425ac70c4753491e3259d9e3ee7ffb0c9974549ec34d22ab940f90b3b`，插入辅助函数证据 `ev_a98fff8890c485b0661ff425f511edfcd88cff03aa3d85d567ff99256f9a04c3`。
- WeType：`/Library/Input Methods/WeType.app/Contents/PlugIns/WeTypeFinderSync.appex/Contents/MacOS/WeTypeFinderSync`，SHA-256 `59e3c6391488f579f4f2053676ce7935eaba2dc36533707be4f5106ee05c10f9`。Swift init `0x100003a64` 在 `0x100003b18` / `0x100003b1c` 构造相同 `/` 小字符串，`0x100003b20` isDirectory=true，`0x100003b24` 调用 URL(fileURLWithPath:isDirectory:)；构造单元素 URL Set，随后对 defaultController 调用 setDirectoryURLs。静态证据 `ev_adbdf21c36e00305aed069240c84b4dff2199b513e9053d11fa2a9e187ae9214`。
- Box：`/Applications/Box.app/Contents/PlugIns/FinderSyncExt.appex/Contents/MacOS/FinderSyncExt`，SHA-256 `d7f3a9cfcfe96913ad14728ea9688fc6df565dfc0d762477d98fe419da40c3c9`。`-[FinderSync registerSyncRootFolder:]` 在 `0x100007f94` 创建空集合，仅在传入 root 非 nil 时加入该 URL，随后 setDirectoryURLs；证据 `ev_5886dc2579bbae49ad01b9437de3359bf1fd5fbe44aa6f9a2f6d32861bc33dd3`。本轮未读取其活体同步 root，没有证实全盘覆盖。

以上把 iRightMenu/WeType 的全盘注册由猜测提升为已安装代码中的明确路径；`/private/tmp/cloudmount-finder-021` 在该范围之内。仍是静态证据，没有读取第三方活体 directoryURLs，也没有证明 Finder 当次把 badge 请求分配给哪个扩展。REA 的 Hopper 结果不提供完整函数 body ranges，未把反编译伪代码当原始源码；路径结论由对应 arm64 指令和调用链交叉核对。没有发现足以指认某个扩展“抢走”请求的运行日志。保持它们当前状态，Finder 会话重建后的回调对照由主代理继续实际验证。

现场性能对比需记录 Oil Find/fseventsd/ProxyBridge 的采样 CPU 和时间窗口，由主代理对齐 benchmark；本轮不停止它们或更改网络配置。编译全部使用独立 scratch，最后精确 benchmark 期间主代理可延后重编译，仅做日志和 GUI 验收。

## 本次验证

```bash
cd /Users/sigurd/Documents/Projects/cloudmount
bash Tests/CloudMountFinderChecks/check.sh
```

脚本仅使用 `.build/finder-optimization-0.2.1`；不更新冻结性能测试的 `.build/debug/cloudmount-offline-check` 或 `Engine/bin/cloudmount-service`。当前本机 SwiftPM 使用 Xcode 原生 products 布局，因此宿主契约测试链接独立 scratch 目录内 `out/Products/Debug/libCloudMountCore.a`；更换构建后端时该 products 路径需对应调整。

检查内容：完整主应用编译；宿主新测试；扩展新测试；原 `scripts/finder-probe/Checks.swift` 的路径、队列、symlink Commands 拒绝、六种 RGBA 图像检查；正式扩展分别以 arm64 / x86_64、macOS 14 最低目标、warnings-as-errors 编译。没有签名、注册、启动 probe；没有人工注入 Finder callback。日志在 `.build/finder-optimization-0.2.1/checks/{run,main-build,host-checks,contract-checks,existing-checks}.log`。

以上检查实际通过：新宿主 9 项断言、新扩展 19 项断言、既有 27 项检查，以及完整主应用和两架构扩展编译。后补的 session/count/ignored 回调日志通过 `xcrun swiftc -swift-version 5 -warnings-as-errors -typecheck -application-extension Sources/CloudMountFinder/*.swift`；为避开最终精确 benchmark，未再做整套重编译，主代理下一次集成构建应包含这些诊断字段。

## 主代理真实验收步骤

1. 新构建独立 DEBUG 宿主打开测试连接，在普通窗口（例如 1100 × 750）及最小窗口（960 × 650）分别查看在线面板。加宽侧栏至允许最大 340 pt 后仍要完整看到两段灰色/橙色说明，复制结果应为完整句子；长缓存路径/远端错误也不得撑宽整个竖向滚动内容。截图与云端保护提示同时检查。
2. 用本任务隔离 root，普通 Finder 与 Open/Save 面板分别核对真实 `directoryURLs → beginObserving → requestBadge → badgeApplied`。没有 requestBadge 时，不能把缺图标归因于绘图，也不能以快照发布/编译/pluginkit 代替验收；用新子目录和独立 session 比较。若普通 Finder 仍缺回调，保持本机扩展开关并在独立账户/VM 复验。
3. 在 root 文件、一级目录、深层目录分别右键，三操作必须 enabled；实点 pin 后核对递归完成及内容，unpin 后核对取消固定，evict 后核对干净非固定内容被释放及 pending/conflict/独立固定子项仍保留。四操作还包含立即同步。测试多选，跨 root/外部混合选择只发布 root 内路径；背景、外部路径不给菜单。超过 256 项菜单不可执行；打开菜单后撤 root 再点击不应入队。
4. 保持项目可见，由宿主发布 ready → pending/conflict → online 等变化，等待两秒并保存可见变化；移除单项 badge/旧 root 时检查已有徽标清除，菜单权限撤销。测试不应先重启扩展再声称刷新成功。

## Finder 侧栏卷名：已完成 Swift / Go 接线，待实际 GUI 验证

修复前 Swift 的两个挂载命令都使用 `127.0.0.1:/`，挂载识别也严格匹配该源，Go Handler.Mount 只接受 `/`。现在离线 v2 配置与 journal 增加可选 `exportName`，新 MSTE 连接使用 `127.0.0.1:/MSTE`，原 `MSTE-<UUID6>` 挂载路径保持不变。旧 journal 缺字段时按旧根恢复；在下次服务启动时从原挂载目录名称移除对应 UUID 后缀后生成并持久保存别名。profile 改名不会改写已有别名，也不改变 identity、volume UUID、端口、token、storePath 或原挂载路径。

本机官方 `mount_nfs(8)` 定义 `server:/path directory`，没有公开 volname 选项。Apple 开源 NFS commit `93733ffccece4daee73bf6306b291d1ae69130c0` 的 `nfs_get_volname` 去掉尾斜线后取最后路径组件；源是 `server:/` 则返回错误，VFS getattr 改取本地 mountpoint 名。因此 Sheru 截图中的 `MSTE-710577` 与该行为一致，但该源码不是本机闭源 Finder 的显示逻辑证明。来源：[Apple mount_nfs](https://github.com/apple-oss-distributions/NFS/blob/93733ffccece4daee73bf6306b291d1ae69130c0/mount_nfs/mount_nfs.c)、[Apple nfs_get_volname / VFS getattr](https://github.com/apple-oss-distributions/NFS/blob/93733ffccece4daee73bf6306b291d1ae69130c0/kext/nfs_vfsops.c#L730)。

实际修改与兼容行为：

- `Sources/CloudMountCore/MountEngine.swift`：OfflineEngineSession/OfflineServiceConfiguration 的 `exportName` 字段、稳定名称生成/验证、离线挂载命令及每个挂载识别调用均接线；恢复校验拒绝非法别名。别名为最多 255 UTF-8 字节的单个组件，只包含 Unicode 字母/数字、空格、下划线、连字符；生成名称最多 64 字符并去掉首尾空格，空显示名回退 CloudMount。
- `Sources/CloudMountCore/Engine.swift`：挂载识别接受旧根和调用者所提供的精确命名源，并继续要求精确 mountPath 和 nfs 文件系统；拒绝其他别名、子目录、尾斜线、其他 host 或文件系统。Legacy rclone 调用不提供别名，因此仍严格只认旧根，旧 rclone 命令不变。
- `Engine/cmd/cloudmount-service/main.go` / `export_name.go`：JSON exportName、CLI `--export-name` 和一致性校验。缺省空值兼容 `/`；CLI 和 JSON 同时提供但不同会拒绝启动。配置别名不会进入 store 身份字段。
- `Engine/internal/nfsserver/handler.go` / `export_name.go`：经主代理确认 Feynman 不再改此 handler 后，已直接添加可选 variadic export 名，保留旧 New/Serve 调用；Mount 接受旧 `/` 和精确 alias，返回相同 guarded filesystem，不做 Chroot，不改变 file handle/UUID，不接受任意路径。
- `Tests/CloudMountCoreTests/NFSExportNameTests.swift` 及更新的 OfflineEngineTests：journal 新旧格式、rename 稳定性、身份/路径/端口不变、精确识别、配置编码及旧 profile 并发预算；35 项相关离线/生命周期测试通过。`Engine/internal/nfsserver/export_name_test.go` 增加同 root/alias 文件句柄及重启稳定检查、真实 TCP MOUNT RPC `/` 和 `/MSTE` 等价且其他路径拒绝；cmd 配置/CLI 测试同时通过。

独立构建/测试命令（Go 路径依据本机安装）：

```bash
swift test --scratch-path .build/finder-optimization-0.2.1 -j 4 --filter 'NFSExportNameTests|OfflineEngineTests|MountEngineLifecycleTests'
cd Engine
/opt/homebrew/Cellar/go/1.25.7_1/libexec/bin/go test ./cmd/cloudmount-service ./internal/nfsserver
/opt/homebrew/Cellar/go/1.25.7_1/libexec/bin/go build -p 2 -o ../.build/finder-optimization-0.2.1/cloudmount-service ./cmd/cloudmount-service
```

源码接线完成后第一次完整 Go build 曾遇到同工作区正在加入回收站实现的缺失方法（guardTrashMutationLocked/addMoveDestinationDependencies）。这些方法补齐后，cmd/nfsserver 测试已再次通过，独立 Go build 与 CLI --help 成功。产物 `.build/finder-optimization-0.2.1/cloudmount-service` 的当次 SHA-256 为 `caf8286a9b93821909bf168b0a64f670b277924827c3c2750e634641a5fd8dff`；未更新 Engine/bin。相关测试日志为 `.build/finder-optimization-0.2.1/export-{swift,go}-tests.log`。共享源码还会继续加入回收站，正式冻结仍需主代理按最终源码重建并重新记录 hash。

Foundation 的 volumeName 仅在 volumeSupportsRenaming 为 true 时可写；volumeLocalizedName 只读。Apple NFS 同份源码把 VOL_CAP_INT_VOL_RENAME 标为 valid 但不 supported，因此不能把设置 NSURL 属性或 diskutil renameVolume 当作 NFS 改显示名的可行实现。没有发现官方 mount_nfs volname 选项。主代理用下面只读程序对隔离挂载保存真实系统属性，比较 Finder 侧栏服务器分组与卷项目：

```bash
xcrun swiftc -swift-version 5 -warnings-as-errors -parse-as-library Tests/CloudMountFinderChecks/VolumeNameProbe.swift -o .build/finder-optimization-0.2.1/checks/volume-name-probe
.build/finder-optimization-0.2.1/checks/volume-name-probe /absolute/isolated/mount
```

程序输出 mountSource/mountPoint/filesystem/volumeName/volumeLocalizedName/volumeSupportsRenaming/volumeIsLocal/volumeURL，不写任何属性、不枚举或修改其他挂载。本代理只编译，未在生产 MSTE 运行。若 source 和卷名均为 MSTE 而侧栏分组仍叫 127.0.0.1，该分组显示属于另一层问题，不把命名 export 当作 Finder 分组名已经修好。不修改 /etc/hosts、不冒充远端 IP、不添加 local mount 标志。

## 离线并发预算与 fixture

`PerformanceMode.offlineTransfers` 在 MountEngine.swift 增加独立预算：balanced=8、throughput=16、lowMemory=2，仅用于 OfflineServiceConfiguration.transfers。原 PerformanceMode.transfers=4/8/2 及 legacy rclone 参数保持原值；旧/新 profile JSON 不需要新增字段。MainViews 的性能行根据实际引擎版本显示对应预算。本轮没有改 SFTP commit 池或 Go HTTP 上限。

现有 cloudmount-offline-check 固定 performance=.throughput，没有独立性能档环境变量；其 actualNFSMount 仍严格要求旧源 `127.0.0.1:/`，主代理需用 journal.exportName 识别精确命名源后才能验收新挂载。本代理未改该 harness 或冻结二进制。

最新现场：主代理确认命名 export 已实际到达挂载；旧 harness 的 `127.0.0.1:/` 硬编码断言产生失败报告 `.test-work/optimization-0.2.1/budget-webdav-v2-webdav.json`。主代理负责 OfflineCheck 和 SSH check 的精确命名源断言。本代理未改这两个 harness；该失败报告不能作为读写性能完成证据，也尚未证明 Finder 侧栏服务器分组已经改名。

`OfflineServiceConfiguration` 新增 `readAheadBytes: Int64`，缺省 0 保留服务旧行为；真实离线连接配置传入 `Int64(profile.performance.readAheadMiB) * 1024 * 1024`。三个固定档分别为 balanced=33,554,432、throughput=67,108,864、lowMemory=8,388,608 字节；没有新增无界或用户任意预算入口，不改 legacy rclone 参数。新增配置 JSON/缺省值及旧 profile 解码测试；Go config/storeOpts 和弱版本小文件连续流由主代理接线，本轮仅修改 Swift 传参，不以 Swift 测试宣称 SFTP 重复下载已解决。

本次 readAheadBytes 接齐后，独立 scratch 的 NFSExportNameTests / OfflineEngineTests / MountEngineLifecycleTests 共 36 项实际通过，日志 `.build/finder-optimization-0.2.1/read-ahead-swift-tests.log`；offline-check 产品独立构建通过，日志 `.build/finder-optimization-0.2.1/read-ahead-offline-check-build.log`。共享源码写入期间曾短暂出现 init extra argument readAheadBytes，字段与调用现已完成，可重新运行全套验证。

## Finder 自定义回收站命令接线

FinderAction 增加 `trash`，标题“移入 CloudMount 回收站”；CloudMountFinderSync 的枚举菜单自然包含该 action，仍使用菜单创建时真实选区、点击时 root 二次校验、本机规范路径及 256 项限制。FinderBridge whitelist 允许 trash；新增 host/extension 队列 roundtrip 测试，既有 probe Checks 的文件数改为 action 数，保留原子写入和 0600 保护。未修改 MainViews 回收站 UI。

主代理必须在 AppModel 新增明确 trash 执行分支，不能沿用未知动作 default→refresh；Go API/恢复列表由另一个代理负责。本代理只生成/接收安全命令，不调用系统 trashItem，也没有实现回收站执行。对接的 FileIntegration actor 可以读取含可选 exportName 的私有 journal；不需要给 MountEngine 增加 trash 转发。

共享树编译复核：主代理的 swift-build.log 曾在 OfflineControl.swift:148/161 因 Parfit 的 TrashItem 尚未落盘失败。本代理没有抢改 OfflineControl；类型文件出现后，`swift build --scratch-path .build/finder-optimization-0.2.1 -j 4 --product cloudmount-offline-check` 已成功（8.60 秒），日志 `.build/finder-optimization-0.2.1/latest-offline-check-build.log`。这说明当前 CLI 产品可以编译，不代表完整回收站 UI/API 已完成；正式冻结需按最新源码重新记录 hash，并更新 fixture 命名源检查。

## Sheru 交接

Sheru (`tech.typesafe.sheru`) 三操作和状态由主代理独立调查；FinderSync 不保证覆盖第三方文件管理器。建议复用 JSON 的五个 action 和本机路径验证作为共同执行入口，但具体菜单安装必须依据 Sheru 实际插件/自定义操作/API 能力。静态系统 Services 或 URL scheme 可提供动作入口，不能自动宣称支持其动态状态徽标。第三方状态接口可以只读 roots/badges，执行请求继续入同一持久命令队列并由主应用二次验证；不要直接读离线数据库、网络或越过脏缓存保护。本轮没有添加 Sheru 支持代码，新增的是自定义回收站队列 action，实际回收站由主代理和其他代理接线。


## 普通 Finder 实际显示结果（2026-10-14）

在独立 probe 的普通 Finder 图标窗口中，暂时停用 iRightMenu Pro 与微信输入法的 Finder 扩展后，六种徽标均实际可见：ready、online、pending、downloading、conflict、error。随后恢复两者，新目录仍显示徽标，说明扩展路由或缓存重建也参与了恢复，不能仅据此断言某一个扩展是唯一原因。用户随后明确选择优先 CloudMount 图标，授权停用这两个 Finder 扩展，现已执行；输入法与应用本身没有退出。

在已有普通 Finder 窗口保持打开时，发布 ready → pending，原绿色勾已实际变为琥珀色省略号，证明状态更新可见。独立证据为 `.test-work/optimization-0.2.1/finder-{before,during,after}-isolation.txt`、`finder-isolation-report.json` 和 `finder-restored-report.json`。正式安装包仍需进行自己的挂载目录与右键菜单验收。

NFS 使用 `nobrowse` 隐藏 Finder 的 127.0.0.1 服务器分组，通过 `~/CloudMount` 收藏入口保留按远端连接命名的目录；NFS export 也采用连接名。该变化不伪造远端地址，不改变原有 Finder 路径。

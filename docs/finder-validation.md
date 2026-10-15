# CloudMount 0.2 Finder 实际验收更新

更新于 2026-10-14 16:24 EDT。下面的原调查记录保留历史边界，当前主应用已经接入共享快照、菜单命令消费、Go 持久同步服务，且构建脚本会嵌入扩展。实际结果见 [界面验收数据](validation-ui-0.2.json)。

在独立 DEBUG 验证宿主、本地 SFTP 服务和真实 Finder／TextEdit 上完成了以下检查：

- Finder 内选中挂载目录显示四个右键项目；实际点击“使离线可用”后，主应用消费命令、递归下载并显示完成，内容校验通过。
- TextEdit 的打开／保存面板可见“已离线可用”和“同步冲突”状态图标。相同扩展在普通 Finder 窗口仍未显示图标，这项验收尚未通过。没有禁用其他扩展、退出 Finder 或修改生产 MSTE 挂载。
- 本机 ad hoc 签名允许扩展加载和执行菜单。当前没有已证实的系统签名加载拒绝；目录观察权与其他扩展重叠是候选解释，需要在隔离账户或 VM 中进一步确认。
- TextEdit 在线替换保存、断网连续两次保存、正常退出应用／服务、断网重启、原路径重新读取最终内容、恢复联网自动回传全部通过。修复备份重命名基准哈希传播和远端目录刷新时间精度后，此完整链路任务清空，相关冲突数为 0。
- 实际冲突菜单的“使用远端版本，保留本地冲突副本”动作成功。早期 document-1 缺哈希误报形成的历史任务仍留作恢复调查证据，没有把它们改成通过记录。
- 登录启动注册／注销开关和系统通知授权状态变化可在界面读取。首次注销后重启曾显示开启，修复为等待系统异步注销完成后，实际“开启→关闭→正常退出→重新启动”仍为关闭，持久注销检查通过。下次真实登录启动、通知横幅或通知中心中的批次展示尚未验证。验证应用的通知偏好、系统通知开关和登录启动开关已经恢复关闭。

16:09 EDT 再次清除本任务自己的两个 probe 注册后，用新 Finder 窗口访问验证挂载目录，普通 Finder 图标仍不可见。此复验没有改变其他扩展的状态，也没有重启 Finder。最终登录启动的异步注销复验发生于 16:08–16:10 EDT。

TextEdit 会提示系统 NFS 宗卷不支持永久版本储存；当前保存的文件及离线回传通过验证，macOS Versions 的历史版本功能不在支持范围内。上述验证隔离于 `.test-work/ui/offline-20261014`，当前安装的 0.1.1 和生产挂载保持运行。

---

# CloudMount 0.2 Finder Sync：实现与验证记录

记录日期：2026-10-14。范围：独立 Finder Sync 源码、构建脚本、临时验证宿主和 entitlements；未修改 Swift Package、主应用、Go 或 `build-app.sh`。主应用发布快照、消费命令及实际文件操作由主代理集成。本记录中的编译产物都位于 `.build/`，没有把扩展嵌入当前安装的主应用。

**结论：源码和编译／签名检查可独立验证；原 probe 的徽标仍未通过。** 已有菜单操作成功不能证明目录观察或徽标工作。此实现不伪造 Finder 回调或计数，也不通过改变其他扩展设置解决冲突。

## 有界定位：证据与主代理下一步（7 条）

现场读取发生于约 16:49 UTC。本机为 macOS 27.0.1（26A434），Swift 6.4；编译目标最低 macOS 14.0。

| # | 证据／定位 | 主代理可执行的下一步 |
| --- | --- | --- |
| 1 | 原 group plist 实际为 `initCount=3, menuCount=1, actionCount=1`；`observeCount`、`badgeCount` 不存在。`root` 与 `extensionRoot` 均为 `/Users/sigurd/CloudMount/CloudMount-Finder-Probe`。已证实共享值传递和菜单操作；目录观察／徽标请求链路没有成功证据。 | 用新 probe 的事件报告核对 `directoryURLs → beginObserving → requestBadge → badgeApplied`，再保存真实 Finder 可见徽标截图。不能以 `init` 或 pluginkit `+` 替代。 |
| 2 | 原 `menu(for:)` 无条件返回菜单，也不检查 selection 是否在 root；因此菜单出现不足以证明 Finder 正在观察该 root。正式源码已加选中项目和路径边界过滤。 | 在 roots 内选择文件查看四项菜单；在外部目录选择文件、右键背景时验证不提供菜单。混合选择仅将 roots 内路径写入命令。 |
| 3 | 已读取原 appex 的 `Info.plist`、entitlements 和 Mach-O：FinderSync extension point 与 principal class 对应，存在 `_NSExtensionMain`，ObjC selector 包含 `beginObservingDirectoryAtURL:`、`requestBadgeIdentifierForURL:`；root 的父目录和目录均为普通目录。没有发现入口／selector 拼写错误。 | 使用新构建的签名产物；先检查真实 `directoryURLs` getter 的事件内容，避免继续猜测入口或 root 字符串。getter 读回也只是配置证据。 |
| 4 | SDK 与 Apple 文档要求初次 `setBadgeIdentifier` 由 `requestBadgeIdentifier` 驱动；更新仅针对曾显示的项目。原 probe 的 `beginObservingDirectory` 没有触发，放在其中的手动设徽标代码没有执行证据。 | 用新 probe 的六个测试文件打开全新目录；只在实际 `requestBadge` 之后检查绘图。正式实现注册显式 RGBA 位图，不在 begin 中预设未请求的文件徽标。 |
| 5 | Apple DTS 指出同一目录只能由一个 Finder Sync 扩展控制，外层目录的扩展可能影响子目录。现场 registry 中 Box、iRightMenu、WeType、Adobe 等有 `+` 条目；仅凭这些条目和进程名不能确定它们实际观察的 roots。观察权重叠是当前首要候选，尚未确认具体覆盖者。 | 保留全部扩展设置，比较新本地测试目录与原目录；点击临时宿主“打开面板（回调对照）”比较 Finder 和 Open 面板的独立 session。若本机各目录均无回调，用干净 VM／独立测试账户复现；不禁用任何现有扩展。 |
| 6 | `beginObservingDirectory` 对同一可见目录只调用一次；另一个仍显示该目录的 Finder 窗口可能保留观察状态。Open／Save 面板启动独立扩展实例，故累积 init 次数也不是当前 Finder 实例状态。 | 仅将测试窗口导航到其他目录再进入，或打开全新测试子目录；按事件 `session`、`pid` 和时间核对。不要退出 Finder。打开面板作为对照，不能替代真实 Finder 验收。 |
| 7 | 日志在 12:41:58 EDT 有旧 probe 的 XPC 4097、无法取得 assertion；12:45:53、12:46:45 有连接中断／重建，最后一次对应原 probe 重编译时间。原 Foundation `NSLog` 正文在 unified log 中显示 `<private>`，日志缺失正文不足以证明 init 未执行。 | 在时间和 PID 对齐后判断是否仍有连接错误。新正式版输出 public event 名，具体路径保持 private；新 probe 将真实事件写入自己的共享容器供 `--report` 读取。不要把历史连接错误当作最新构建的必然根因。 |

来源：[Apple directoryURLs](https://developer.apple.com/documentation/findersync/fifindersynccontroller/directoryurls)、[初次与更新徽标的调用要求](https://developer.apple.com/documentation/findersync/fifindersynccontroller/setbadgeidentifier%28_%3Afor%3A%29)、[观察回调与 Open／Save 独立实例](https://developer.apple.com/documentation/findersync/fifindersyncprotocol/beginobservingdirectory%28at%3A%29)、[Apple DTS 对目录重叠限制的说明](https://developer.apple.com/forums/thread/756711)。目录重叠的本机诊断属于依据这些来源的推断，尚无其他扩展实际 roots 的证据。

## 正式扩展契约

- bundle：`com.sigurd.cloudmount.finder`。
- app group：`group.com.sigurd.cloudmount`。
- `UserDefaults(suiteName:)` 只读取 `finderSnapshot` 的 `Data`，用 `JSONDecoder` 解码以下结构。不访问 privateKey、凭证、挂载文件内容或网络，也不运行引擎。

```json
{
  "roots": ["/Users/sigurd/CloudMount/Example"],
  "badges": {
    "/Users/sigurd/CloudMount/Example/report.pdf": "ready",
    "/Users/sigurd/CloudMount/Example/audio.wav": "downloading"
  }
}
```

路径必须是绝对 POSIX 路径；badge keys 是文件／目录的完整路径。允许 `ready/downloading/online/pending/conflict/error` 六种值；未知值、相对路径、NUL 和 roots 外的 badge 被过滤。只做词法路径规范化，不调用 `resolvingSymlinksInPath` 或 `stat`，避免访问挂载／网络；宿主应发布与 Finder URL 一致的路径。命令消费者需按当前挂载配置再次验证路径，尤其是 symlink 和文件已被移动的情况。

初始化总是设置 `directoryURLs`，缺少或无效快照时为空。主线程 common run loop 的 2 秒 Timer 重新读取 Data；内容未变则不刷新。变化时更新内存，更新曾收到真实 badge 请求的 URL；删 badge 使用空 identifier。移除 roots 时先清已有徽标，再移除目录注册。没有任何已显示文件回调时，Timer 不会枚举目录主动伪造徽标请求。`endObservingDirectory` 清理该目录直接子项的追踪；Finder API 不提供每个滚出视野文件的退出回调。

四项菜单仅在 `.contextualMenuForItems` 且存在 roots 内的实际 selected URLs 时返回。点击绑定菜单创建时的选择，并重读快照检查当前 roots；不会退回到右键背景或 targetedURL。点击只入队，不表示远端操作已执行。

| 显示文字 | action |
| --- | --- |
| 使离线可用 | pin |
| 仅在线 | unpin |
| 释放本地空间 | evict |
| 立即同步 | sync |

`FileManager.containerURL(forSecurityApplicationGroupIdentifier:)` 定位容器，写入 `Commands/<UUID>.json`：

```json
{
  "version": 1,
  "id": "747DE625-3CCC-4EA8-86F0-7108D15CD60C",
  "action": "pin",
  "paths": ["/Users/sigurd/CloudMount/Example/report.pdf"],
  "createdAt": "2026-10-14T17:00:00Z"
}
```

上述为协议示例，不是 Finder 实测命令。UUID 同时用于文件名和 `id`。目录新建权限 `0700`；同目录独占创建临时文件 `0600`，完整写入并 `fsync`，通过 `renameat` 原子发布。拒绝 symlink Commands 目录，失败不发布半个 JSON，临时文件在退出时清理。不依赖 Darwin／DistributedNotificationCenter；主应用可轮询只消费 `*.json`，检查 version、action、paths，按 id 去重并记录执行结果。

## 构建与主应用接线

先由主代理完成主应用构建，再单独执行：

```bash
cd /Users/sigurd/Documents/Projects/cloudmount
bash scripts/build-finder.sh "$PWD/dist/CloudMount.app" "${CLOUDMOUNT_SIGN_IDENTITY:--}"
```

脚本接受宿主 `.app` 路径和 identity，生成扩展 plist，通过 `swiftc -parse-as-library -application-extension -framework FinderSync -framework AppKit -Xlinker -e -Xlinker _NSExtensionMain` 编译，签 appex，再嵌入 `Contents/PlugIns/CloudMountFinder.appex`、保留现有宿主 entitlements 并添加 group、重签宿主。不使用 `--deep` 重新签嵌套引擎；最后分别验证扩展和宿主完整签名。bundle ID 必须是宿主 ID 的子域；同名位置已有其他 ID 的扩展时拒绝覆盖。`CLOUDMOUNT_ARCH` 支持 `arm64/x86_64`，默认本机架构；`CLOUDMOUNT_MIN_MACOS` 默认 `14.0`。脚本不会注册、启动、安装主应用或改变扩展开关。

这次未执行 `build-app.sh`，未给已安装 CloudMount 重签。`CloudMountFinderHost.entitlements` 是主代理可用的 group 模板；构建脚本合并宿主现有权限，避免丢失已有能力。实际主应用必须写入 JSON **Data**，例如 `defaults.set(try JSONEncoder().encode(snapshot), forKey: "finderSnapshot")`，并读取上面定义的命令目录。证书／发布配置以及真实主应用的命令执行不在本次编译验证结论内。

## 本次代码／编译验证

```bash
cd /Users/sigurd/Documents/Projects/cloudmount
bash scripts/finder-probe/check.sh
```

此脚本只使用 `.build/finder-validation` 的 compile-only 宿主、代码检查产物，以及 `.build/finder-probe-v02` 的独立验证宿主。它不启动／注册任何扩展，不调用 Finder 回调。实际完成的检查：

- 四个 entitlement plist 和 shell 语法。
- roots 规范化与去重、路径边界与 `..` 逃逸、相对／NUL／非 file URL、混合选择过滤、删除 roots 后选择失效、未知／缺失 badge 和 Codable 往返。
- 四种 action 的完整 JSON、version／UUID／paths、文件 `0600`、原子提交后无临时文件、空命令和 symlink Commands 拒绝。
- 六种 64 × 64 RGBA 位图可编码 PNG；已人工查看 `ready.png`，圆形勾号绘图正常。位图有效仍不代表 Finder 显示。
- 正式 `com.sigurd.cloudmount.finder` 与独立 probe 的 arm64 编译、`_NSExtensionMain` 入口、嵌入后 `codesign --verify --deep --strict`，宿主已有 network entitlement 保留及 group 添加。
- 正式源码另以 `x86_64-apple-macosx14.0`、`-warnings-as-errors` 成功编译；仅证明交叉编译，不代表 Intel Finder 运行验收。
- 签名 probe 的独立 CLI 进程在 `.build/finder-validation/local-probe-root` 准备六个文件，另一进程读回共享快照与 container。`host-smoke-report.json` 的 `events` 和 `commands` 均为空，没有把 CLI 发布计为 Finder 回调。SDK 指出 `UserDefaults.synchronize()` 不应使用；初次 smoke 中它返回 false，但另一进程和 group plist 均已读到 Data，已移除该错误判据并用跨进程读取验证。
- 已用 `--watch 4` 验证同一长驻 CLI 进程每 2 秒读取 defaults，同时另一进程将 `ready.txt` 改为 error。`snapshot-watch.jsonl` 的四次实际采样依次为 `ready/error/error/error`；未调用 synchronize，也未启动 Finder 扩展。确认当前环境跨进程刷新可用，仍需实际 Finder Timer 和可见图标验收。检查后恢复六文件的原始快照。

日志／产物：`.build/finder-validation/check.log`、`code-checks.log`、`formal-build.log`、`probe-build.log`、`code-check-artifacts/*.png`；正式 compile-only appex 位于 `.build/finder-validation/CloudMount.app/Contents/PlugIns/CloudMountFinder.appex`。compile-only 宿主不能替代主应用，不应注册此正式 bundle fixture 与已安装应用竞争。

## 主代理的最小真实验证流程

新的 probe 与原 probe 隔离：宿主 `com.sigurd.cloudmount.probe.v02`，扩展 `com.sigurd.cloudmount.probe.v02.finder`，group `group.com.sigurd.cloudmount.probe.v02`。使用相同正式扩展源码，编译条件仅切换 group 并加入真实事件记录。原 `.build/finder-probe` 原样保留。

```bash
cd /Users/sigurd/Documents/Projects/cloudmount
bash scripts/finder-probe/build-host.sh
app="$PWD/.build/finder-probe-v02/CloudMountFinderProbeV02.app"
host="$app/Contents/MacOS/CloudMountFinderProbeV02"
root="$HOME/CloudMount/CloudMount-Finder-Probe-v02"
"$host" --prepare "$root"
"$host" --report > .build/finder-validation/before-ui.json
bash scripts/finder-probe/launch-host.sh "$app"
```

`--prepare` 创建六个本地测试文件并只发布 `finderSnapshot`；不覆盖已有文件。`launch-host.sh` 是明确启动动作，只注册／启用 v02 probe，自身也不会关闭 Finder、原 probe 或其他扩展。实际 CUA 操作由主代理完成：

1. 在真实 Finder 中进入新 root，显示六个文件并保存截图。对照 `--report` 中的真实 `directoryURLs`、`beginObserving`、`requestBadge` 和 `badgeApplied`，检查路径、session、PID；观察和绘图提交不是可见徽标验收的替代品。
2. 选中文件查看四项菜单；分别点击四项，报告中应出现四个实际 `commandQueued` 和四个对应 action 的 JSON。比较路径、UUID、version、createdAt 与 `0600`；后台未集成时文件留在队列，不宣称操作已同步完成。
3. 保持文件可见，从命令行改变快照，等待约 2 秒：

   ```bash
   "$host" --state "$root/ready.txt" error
   "$host" --report > .build/finder-validation/after-state.json
   ```

   保存 ready → error 可见变化截图。不得重启扩展制造刷新成功。
4. 发布 `--clear`，验证已有徽标清除和菜单消失；然后 `--prepare "$root"` 恢复。亦可 `--snapshot ABSOLUTE_JSON` 发布另一组 roots，检查旧范围撤销、新范围可用。
5. 外部目录／背景右键应没有本扩展菜单。若没有观察回调，用新的测试子目录和宿主“打开面板（回调对照）”做上表对照；不改变其他扩展开关，不退出 Finder，不动 MSTE 挂载。

```bash
"$host" --report > .build/finder-validation/after-ui.json
bash scripts/finder-probe/inspect.sh "$app" > .build/finder-validation/inspection.log 2>&1
```

`--report` 只汇总 `FinderProbeEvents/*.json` 的真实事件和 Commands 文件，不写计数，不清日志。报告默认累计，需按 session／PID／时间对齐本次 UI 动作。正式扩展不编入这些事件文件写入；只有统一日志 event 名。事件目录增长只发生于 probe 验证，主代理完成后可归档报告；脚本不自动卸载／清理运行中的 probe。

`--watch 1...10` 是无需界面的快照采样工具，每 2 秒打印一次实际解码的快照，保持同一个 defaults 实例；它不写事件或调用 Finder callback。可先运行 `--watch 4`，在第一条采样后从另一个终端执行 `--state`，复核跨进程状态传递。

| 验收层 | 当前状态 |
| --- | --- |
| 正式／probe 源码编译、签名、路径／命令／位图检查 | 已通过，见本次日志 |
| 原 probe 的真实菜单和一次点击 | 已有现场证据，`menuCount=1, actionCount=1` |
| 原 probe 的 observe／badge callback 和可见徽标 | 未通过；无回调计数、未见徽标 |
| 新 probe 的真实 Finder callback、可见六种徽标、四项点击和 2 秒更新 | 待主代理 CUA 验证 |
| 正式主应用快照发布、命令消费、MSTE 挂载端到端效果 | 待主代理集成；本次未更改或结束挂载 |

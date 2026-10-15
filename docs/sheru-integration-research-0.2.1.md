# Sheru 本机集成有界调查

调查日期：2026-10-14。目标为本机 `/Applications/Sheru.app`（bundle id `tech.typesafe.sheru`，版本 `0.1.17`）和 CloudMount 工作区源码。范围限于 Sheru 随包 WebUI、`connectors/*/manifest.json`、`connectors/*/extension.js`、扩展 runner 线索、官方扩展文档，以及 CloudMount 现有 Finder 接口。未启动 Sheru、未执行扩展代码、未读取用户连接数据或凭据，也未修改应用包和用户设置。

## 发现

1. **Sheru 有扩展机制，但本机随包范例证明的是文件节点／服务连接器。** 四份 connector manifest 均采用 `id/name/class/icon/runtime` 结构；GitHub、Linear、Notion 是 `class: service`，ADB 是 `class: fs-provider`。四个 JS 默认导出均为 `defineExtension({connector: ...})` 或 `defineExtension({node: ...})`，暴露 `listPage`、`read` 和可选的节点命令处理器。REA 对 connectors 目录的静态分析完整覆盖了 4 个 JS 文件（应用目录清单 complete；语义图状态 unknown，不能把语义未知解释为不存在）。Evidence：`ev_f5fda11a4253a5d8aacba0aa385cb340101982ab19be8fdc75445a39a92ae87b`，目录 SHA-256 `1bb2abd921dd0d6471fd8346483b39e7cb8cdfced6c835c72f69f9f5ca965e77`。

2. **官方扩展概念文档描述了 context-menu contribution，但没有证实本机 0.1.17 接受它。** 文档将菜单项定义为指向稳定 command id 的声明式 contribution，并由 `when` 谓词门控；命令逻辑由 handler 执行。它还列出 `commands`、`menus`、`keybindings`、`openers`、`launchers`、`sidebarItems` 等 `contributes` 项。[Sheru 扩展概念](https://sheru.app/docs/extensions/)。不过官方 manifest 参考同时指出其发布的 `manifest.schema.json` 校验的是单节点形状，`additionalProperties: false`，并要求在编写 `contributes` 前先核对 schema；该页没有给出该 bag 的菜单字段 schema。[Sheru manifest 参考](https://sheru.app/docs/extensions/manifest/)。随包四份 manifests 都没有 `contributes`，所以菜单 API 对已安装版本属于**文档提及、未由本机包证明可注册**。

3. **Sheru 的本地磁盘不是扩展 connector。** 官方概念文档明确称本地磁盘是 `provider = "builtin-local"` 的内置节点，展示在 “This Mac”、Home、Locations，不属于 Connections。因而新建一个普通 `fs-provider` 只会产生扩展自己的文件节点；它不能据现有证据覆盖 Sheru 的本地文件列表，也不能据此在 Sheru 的 This Mac 右键中增加 CloudMount 动作。[Sheru 扩展概念](https://sheru.app/docs/extensions/)。

4. **如果本机版本支持通用 menus，路径与动作仍需通过宿主命令桥接。** 官方概念模型要求菜单 contribution 引用 command id，不能携带 JS closure；扩展 runner 文档描述 `sheru-extension-runner --extension-dir <manifest dir>`、每个节点实例一个 runner，以及经 host gate 的 `host.exec`、`host.http`、`host.secret` 回调。[Sheru runner 文档](https://sheru.app/docs/extensions/runner/)。已读文档没有说明菜单处理器收到的本地选中项路径结构，也没有提供 `builtin-local` 对应菜单触发和参数示例。runner 说明的单节点 `node.commands` 是节点命令，与通用 `contributes.commands/menus` 是不同层；不能把前者当成后者的已验证实现。

5. **状态图标／badge 没有查到扩展贡献点。** 官方概念页列出的通用 contribution points 包含菜单、命令、快捷键、打开器、启动器、侧栏项和面板；未见 per-file status badge 或向 `builtin-local` 文件项附加状态的贡献点。随包 WebUI 的文件列表有行内图标和状态文字实现，但仅凭这些 WebUI 表现不能证明外部扩展可注入状态。REA 对 WebUI 的分析因 `main.js`、`icon-scene.js` 超出分析器堆限制而 semantic coverage partial；其 Electron/IPC 统计为 0，也不构成 badge API 不存在的证明。Evidence：父分析 `ev_605173a8ac775f4ec40ac57c4269473e944b9b0a22558d03768cad5ac51857e3`；WebUI SHA-256 `1074d69b76a3d93390685dcfaf4b12627e031ac0907b7ebe441d8d162cd7702d`。

6. **CloudMount 已有的 Finder 交接协议适合作为本地设计参考，但不能由 Sheru 扩展直接复用。** CloudMount Finder Sync 当前提供四项路径命令 `pin/unpin/evict/sync`，以 App Group `group.com.sigurd.cloudmount` 中原子发布的 JSON 命令交给主 App；主 App 验证路径属于已挂载连接后调用 `engine.pin/unpin/evict/refresh`。状态快照也通过 App Group 发布，并以 Finder badge 显示 `ready/downloading/online/pending/conflict/error`。证据位置：[FinderCommand.swift](../Sources/CloudMountFinder/FinderCommand.swift)、[FinderBridge.swift](../Sources/CloudMount/FinderBridge.swift)、[CloudMountFinderSync.swift](../Sources/CloudMountFinder/CloudMountFinderSync.swift)、[AppModel.swift](../Sources/CloudMount/AppModel.swift)。Sheru 扩展没有 CloudMount App Group 授权；其 runner 文档也没有 Sheru 与 CloudMount 共享容器的机制，不能把该队列当成 Sheru 已能调用的接口。

7. **最小适配建议：先验证宿主 contribution contract，再加窄权限的 CloudMount 本地命令入口。** 若本机 Sheru 0.1.17 的真实 schema/运行代码确认 `contributes.menus` 能匹配 `builtin-local` 文件并提供所选本地路径，则 CloudMount 增加一个受控 CLI 或本机 IPC 命令入口，让受信任 Sheru extension 将 action + paths 交给 CloudMount；CloudMount 再按自身已挂载根目录和连接状态校验，并调用现有 pin/unpin/evict 逻辑。不要让扩展直连 rclone/NFS/VFS cache，也不要假定共享 App Group。若宿主不给菜单回调参数或不能匹配本地节点，就需要 Sheru 核心增加面向 builtin-local 的菜单／selection API，普通 connector 无法实现。状态徽标需 Sheru 提供每文件 metadata/status contribution 或 CloudMount 扩展后的本地浏览器；当前可证实的最低范围只到 CloudMount 自有 Finder badge。

8. **发现本机已有 Finder Services 文件夹入口，可作为无需 Sheru 扩展 API 的落点。** Sheru 0.1.17 `Info.plist` 的 `NSServices[0]` 声明 `NSMessage=openInSheru`、`NSPortName=Sheru`、接收 `public.file-url` 与 `NSFilenamesPboardType`，并限定 `NSSendFileTypes=public.folder`；Finder 菜单标题为 “Open in Sheru”。原生字符串还显示设置文案 “Adds an Open in Sheru item to Finder's right-click Services menu for folders. Takes effect on the next right-click.”，对应偏好键 `enabled_services_menu`。这是明确注册的**打开文件夹**服务，不是向 Sheru 内部文件列表注入操作，也不代表选中文件可用。CloudMount 后续可提供自己的 Finder Quick Action/Service，或以 Services 工作流接收 Finder 传来的文件 URL，再路由到 CloudMount；但这条链路的用户交互与选中文件支持需要独立实现/验收。证据：`/Applications/Sheru.app/Contents/Info.plist` 的 `NSServices`，以及 `/Applications/Sheru.app/Contents/MacOS/Sheru` 原生 strings。Apple 说明 Finder Quick Actions 可针对一个或多个文件执行操作：[Use Quick Actions on Mac](https://support.apple.com/guide/mac-help/use-quick-actions-mchl97ff9142/mac)。

## 尚未证实

- 本机 Sheru 0.1.17 实际打包的 manifest JSON Schema、菜单 contribution 注册路径与谓词语法。
- 菜单 handler 能否取得所选 `builtin-local` 路径，以及路径是否为标准本地绝对路径。
- 外部扩展能否影响 Sheru 本地文件条目的状态徽标，或获取状态轮询/事件更新。
- Sheru 官方概念文档和安装版 0.1.17 是否同一 API 版本。公开文档描述的通用 contribution 模型比本机内置 connector 的 manifest 用法更广；本调查未从该安装包中找到可验证的 schema 文件。
- Sheru `NSServicesStatus` / `enabled_services_menu` 的设置读写路径、Services 开关实际显隐逻辑，以及服务对文件夹 URL 的具体处理行为。本轮只静态读 Info.plist 和原生字符串，没有运行 Services 菜单。
- CloudMount 自有 Quick Action 若要直接操作所选文件，需有正式的本地 IPC/命令入口及多文件参数验证；当前 CloudMount Finder 交接队列服务于 Finder Sync 挂载根目录，不是 Finder Services provider。

## 续查：Schema、dispatch、最小节点与官方源码

### Schema 与源码公开情况

本次沿着官方 manifest 文档继续查找：

- 官方页面给出的用户安装目录是 `~/.sheru/connectors/<id>/`，每个直接子目录中放 `manifest.json` 和 entry module；id 必须与目录名相同。[Runner 文档](https://sheru.app/docs/extensions/runner/) [Manifest 文档](https://sheru.app/docs/extensions/manifest/)
- 文档未链接 GitHub 源码仓库或可下载的 `manifest.schema.json`。尝试的 `https://sheru.app/docs/extensions/manifest.schema.json` 返回站点 404；文档提及 schema 随 `@sheru-app/extension-sdk` 发布，但公共 npm registry 对该包路径返回 404。本轮不能提供官方源码仓库链接，也不能取得 schema 原文。GitHub code search 的公开 API 要求认证，搜索失败不等于源码肯定不存在。
- 官方概念页只描述了 `contributes` 的候选键名；manifest 页声明实际 schema 是单节点形状且 `additionalProperties: false`，并明确要求先查 schema 才能写 `contributes`。因此下面不提供猜测的 `contributes.menus` JSON。

### 已证实可装载的最小节点形状

官方 manifest 必填字段和本机内置 GitHub 示例支持以下**节点扩展**清单形状。它是给 Sheru 增加一个服务文件节点的模板，不是给 `builtin-local` 注入右键菜单；`extension.js` 仍需按 SDK v2 导出 `node.fs.list` 与 `node.fs.read`，否则不是完整可工作的节点。

```json
{
  "id": "cloudmount",
  "name": "CloudMount",
  "class": "service",
  "runtime": {
    "type": "sheru-ts",
    "entry": "extension.js"
  }
}
```

目录形状为 `~/.sheru/connectors/cloudmount/manifest.json` 和 `~/.sheru/connectors/cloudmount/extension.js`。Runner 用 `sheru-extension-runner --extension-dir <该目录>` 读取 manifest 并导入 entry；这是官方文档记载的运行方式，不代表本轮已安装或运行。要让该节点上的项目有服务命令，entry 使用 `node.commands.list` 返回 `{commands:[{id,title,args?}]}`，并由 `node.commands.invoke` 处理 `{command,path,args}`；WebUI/宿主通过 `commands.list`、`commands.invoke` 方法路由节点命令。随包的 GitHub connector 已按此旧式 `connector.commands`/`invokeCommand` 接口实现 GitHub 评论、关闭等操作，但只能证明命令属于 GitHub 节点。

### 本机 WebUI 与原生 dispatch 证据

- WebUI 静态源码中有一处 `menu.action` 事件接收器：`action === "newTab"` 时新建 tab，其余动作交给当前视图 command handler。没有发现它把通用 `contributes.menus` 注册项送进文件行右键菜单的代码。
- WebUI 的 `commands.list`/`commands.invoke` 命中位于内嵌 mock backend：按示例 GitHub issue path 返回 `github.comment`、`github.close`，invoke 返回 `mock: ...`。这是演示／mock 路径，不能当作本机运行时通用 contribution 注册器。
- 本机 `sheru-extension-runner` 中可见 SDK dispatch case：`node.describe`、`fs.list`、`fs.read`、`commands.list`、`commands.invoke`，以及 `host.exec/http/secret`；没有发现菜单 contribution dispatch。Runner 解析 `<dir>/manifest.json` 并按 `runtime.entry` 导入模块。
- 主程序二进制有 WebKit `getContextMenuFromProposedMenu:forElement:userInfo:completionHandler:` selector，但没有与扩展 `command` 或所选路径形状相配的字符串证据。selector 只说明 WebKit context-menu 回调存在，不能证明它接入 Sheru 扩展系统。

### 实际可用的 Sheru 内部右键边界与替代

本机扩展可依官方 SDK v2 在**自己的 connector 文件节点**上声明 `commands.list/invoke`；官方概念模型也说通用菜单 contribution 能引用 command id。但安装版静态证据没有证明可把该命令注册到 `builtin-local`，也没有找到全局菜单 JSON 或 selection 参数。CloudMount 可走的 Sheru 内部替代是提供独立 CloudMount service connector，把挂载树投影成 Sheru 节点，并在这些投影条目上提供命令；这样用户在 Sheru 里操作 CloudMount 节点，而不是 Sheru “This Mac” 里的同一文件条目。connector 若需修改 CloudMount 状态，可通过 manifest 的 `execTools`/宿主 `host.exec` 调用 CloudMount 后续提供的窄命令入口，仍需实现和端到端验证。

另一个本机已确认入口是 Finder Services：Sheru `NSServices` 当前只接收文件夹并执行 `openInSheru`；原生设置文案可开关 Finder 右键 Services 中的 “Open in Sheru”。Apple Quick Actions 可为 Finder 选中的一个或多个文件提供工作流入口，但不能据此宣称它会出现在 Sheru 内部列表的右键菜单。[Apple Quick Actions 指南](https://support.apple.com/guide/mac-help/use-quick-actions-mchl97ff9142/mac)。

## 证据与方法边界

- REA 仅作静态分析，没有执行 WebUI 或扩展。Connectors 分析的应用文件清单完整，但语义关系仍有大量 unknown；WebUI 因分析器堆限制为 partial。字符串或语法节点出现不单独作为功能可用证据。
- Sheru 本地 runner 是 arm64 Mach-O。仅检查其文件类型和有限字符串；没有原生反编译或运行。
- Sheru 主程序 `Info.plist` 是静态读取；原生 strings 只作线索，不能证明偏好 UI 的完整写入逻辑或运行时 Services 菜单状态。
- 官方网页为调查当日可访问的公开文档，链接用于后续核对；其内容不能自动证明已安装 0.1.17 与文档当前版一致。

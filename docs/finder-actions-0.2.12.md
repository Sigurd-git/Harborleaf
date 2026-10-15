# CloudMount 0.2.12 文件操作兼容与验收

本版针对 Sheru 0.1.17 arm64 的原生 CloudMount 视图，延续 0.2.11 的 Quick Look、打开方式、离线图标与永久删除策略。

## 快速导航后的粘贴

旧版本的 Sheru 在导航时先更新 ContentViewController.currentLocation，异步读取完成后才替换 activeBrowser.root；原生 performPaste 直接读取旧 browser.root。这会把“进入新目录后立即粘贴”送到旧目录。

现在在 Paste/Paste and Move 入口捕获目标 location、导航代次、剪贴板代次和对应 CloudMount 的内核挂载身份。只有 activeBrowser.root 与目标完全一致、加载结束后才调用原生操作。继续导航、剪贴板改变、重挂载或退出页面取消尚未派发的请求。等待最多 8 秒，超时提示未执行，不偷偷回退到旧目录。断连后仍识别旧挂载路径并拒绝执行；插入无关卷不取消正常请求。

实测：独立 WebDAV 服务对 PROPFIND 延迟 2 秒。快速进入 Gamma 并按 ⌘V，日志先记录 deferred=true，2.132 秒后记录 destination match 才派发；Gamma/copy-proof.txt 内容与源文件一致。另一轮等待期间按 ⌘↑，日志记录取消，没有向 Alpha 写入 drag-proof.txt。此处的 2.132 秒是测试注入延迟，不是正常粘贴的固定等待时间。

## 路径菜单

Copy Path 复制原挂载路径，每个选中项目一行；Reveal in Finder 调用系统文件定位接口并选中原挂载文件。支持文件、文件夹及挂载根目录，不生成导出副本。菜单启用仅读取本机状态，点击后后台验证会话、选区和挂载身份。混合未知来源、符号链接、异常路径或已失效挂载会被拒绝。

实测：从连接器复制测试文件路径，在 Go to Folder 文本框回读为原挂载文件绝对路径；Reveal in Finder 打开 Gamma 并选中 copy-proof.txt，Finder 路径栏和预览内容一致。初次候选使用空 paths 数组被真实 CLI 拒绝，修正为根路径后通过；新增生产请求与实际服务端验证规则的契约回归，确认旧的空数组请求会失败。

## 新建与目录状态

New Folder 和 New File 在操作前保存展开目录、存活选择和滚动位置。原生名称对话框只在确认后启动恢复；取消不恢复。直接创建 untitled 条目再刷新也受保护。父目录展开恢复限定当前视图与目标目录，用户继续操作、导航或重新挂载会取消旧恢复。

实测：连接器中 Alpha、Deep 两层展开时执行 New Folder 和 New File，创建成功后两层仍展开。此检查不声称新条目会自动进入重命名；保留的是此前的选区和目录状态。

## 拖放

Sheru 0.1.17 原生列表拖出与 dropTargetDirectory 只接受本机 FileNode，连接器 RemoteNode 不能直接拖动。CloudMount 增加同连接列表拖放接入：把文件或文件夹拖到目标目录行上执行移动；使用仅当前进程可解析的短期 token，经后台身份和路径检查后操作原挂载文件。拒绝覆盖同名目标、根目录移动、把目录拖到自身子目录，以及失效挂载。保留原有拖入 Favorites 的目录 token。

实测：自动拖动工具没有触发移动，用户在同一候选中用鼠标将 drag-proof.txt 拖入 Alpha/Deep，确认两层仍展开；随后 AX 再次核对两层展开，读取本机挂载与 WebDAV 夹具确认源位置已不存在、目标内容及 SHA-256 完全一致。新建文件夹和文件也在最终候选中再次验证，Deep 展开与原文件仍保留。多选、文件夹、碰撞和中途失败由实际临时文件测试覆盖，未分别做真实 GUI 验收。

## 测试、安装与限制

11 组原生桥接回归共 1,376 项检查通过；核心 Swift 测试 128 项通过，无跳过，包含真实签名候选、官方备份、原子恢复及本机 NFS 夹具。最终候选的快速导航再次记录 deferred=true，31 ms 后目标匹配才派发，文件落入 Alpha，内容核对一致；目录缓存命中，本次没有重复两秒延迟。Copy Path 回读及 Finder 选中文件也在最终候选复验通过。

已原子安装 CloudMount 0.2.12（build 18）及 Sheru 0.1.17 的 0.2.12 桥接。生产校验器返回 loaded，验证当前进程出生时间、可执行文件与桥接摘要；已安装 CloudMount 的全部可执行文件与构建 manifest 一致。安装前正常退出并安全卸载，旧应用完整备份。MSTE 与 slab-mac 恢复在线，排队、上传、错误、冲突均为 0。MSTE 仍为 ~/CloudMount/MSTE，收藏、AI 缩略图、离线徽标及原缓存可用。详细结果见 [验收记录](validation-finder-actions-0.2.12.json)。

- 原生桥接使用精确核验过的 Sheru 0.1.17 构建，其他版本必须重新核验。
- 本次拖放支持同连接的列表目录行；不支持跨连接、外部文件来源、按住 Option 复制或图标视图接收。
- 多文件移动不具备整体事务回滚；失败时停止剩余项并报告已移动数量。
- Sheru 原生 New Folder / New File 遇到既有 untitled 同名项仍提示已存在，本版不改变其自动命名和命名对话框行为。
- 原有 Finder Sync、缓存与同步引擎未在本版修改；永久删除策略不变。
- 不承诺 Finder 全部能力；通用差异见 [0.2.11 兼容表](finder-behavior-0.2.11.md)。该表中快速粘贴、路径菜单及新建/拖放的旧限制以本版最终记录为准。

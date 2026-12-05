# Harborleaf 的 Marta 插件

Harborleaf 0.2.4 为官方 Marta 0.8.2 / Lua API 2.2 提供右键菜单、当前选择的实时状态栏和状态详情。通过 Marta 文档化的 Lua / Swift 接口加载 `libharborleaf.so`，不修改 Marta 程序、签名、主题或快捷键。Marta 本体不随 Harborleaf 分发，请从 [官网](https://marta.sh/download/)安装。

## 安装与恢复

安装 Harborleaf 0.2.4 或兼容的新版本、Marta 后，正常退出 Marta，再运行构建产物中的安装脚本：

```sh
bash /absolute/path/Marta-Harborleaf/install.sh
```

源码构建：`bash integrations/marta/build.sh`，产物在 `dist/Marta-Harborleaf`。然后运行 `bash dist/Marta-Harborleaf/install.sh`。安装脚本拒绝覆盖运行中的插件；更新前备份现有插件到 `~/Library/Application Support/Harborleaf/Marta-backups/<时间>/harborleaf`，仅复制到 `~/Library/Application Support/org.yanex.marta/Plugins/harborleaf`。不修改 Marta 本体和用户其他配置。

卸载时正常退出 Marta，移走上面的 `Plugins/harborleaf` 文件夹，再启动 Marta。恢复旧版时从备份复制回该文件夹。安装目录中的 `plugin-manifest.json` 记录原生库、Lua、说明和安装脚本的校验和及测试宿主版本。

## 右键操作

在 `~/Harborleaf/<连接>` 中选择文件或文件夹，右键操作：

| 菜单 | 用途 |
| --- | --- |
| 使离线可用 | 固定并下载完整内容，文件夹递归枚举、下载，联网后继续纳入新增内容。 |
| 仅在线 | 取消所选项目的固定规则；现有缓存可以继续保留，也可能被自动淘汰，并不等于立即释放空间。 |
| 释放本地空间 | 清理可淘汰缓存，保护独立固定子项、未同步修改、冲突及使用中文件；不删除远端内容。 |
| 永久删除 | 不放入废纸篓，无法撤销；离线删除将在联网后同步。确认框默认取消。根目录、只读连接和忙碌时不提供此菜单。 |
| 立即同步 | 提交同步请求；操作已提交不代表远端同步已经完成。 |
| 查看同步状态 | 显示当前选择的状态、联网／暂停状态、待同步及冲突数量、各操作用途。 |

只在整组路径都属于同一已验证 Harborleaf 挂载时显示插件菜单。普通本地目录、非本地文件系统、混合连接、路径越界和超过 256 项的选择拒绝执行。只读连接仅提供状态查看。当前目录空白处右键提供目录操作，始终排除永久删除；当前目录菜单和 Actions Panel 中相应名称带“当前文件夹：”前缀。

插件追加自己的菜单，Marta 自带的 `Move to Trash` / `Delete` 仍由 Marta 处理。Harborleaf 文件请使用插件的 **永久删除**，以保留根目录保护、确认、操作 ID 和不确定结果提示。不会为 Harborleaf 创建回收站，也不会修改本地其他卷的删除策略。

## 状态显示及限制

状态栏随当前选择显示 `☁ 仅在线`、`✓ 已离线可用`、`↓ 正在下载`、`↻ 待同步`、`⚠ 同步冲突`、`× 同步错误`。多选时按状态汇总数量；详情最多列出 12 项并明确剩余数量。未知状态显示“状态未就绪”，不视为已同步。普通目录清除插件状态文字。

**Marta API 2.2 没有文档化的逐行徽标、图标替换或自定义状态列接口。** 当前交付是官方状态栏和详情，不能描述成 Finder 式逐文件图标。Finder 扩展保持独立。

Lua 通过 `listModelHandler` 跟踪列表、目录和选择变化，仅持有弱窗格上下文。主线程约每 0.5 秒更新状态文字，不刷新目录、不执行 CLI、不访问远端。后台每 2 秒只查询最近关注的挂载与路径；挂载发现有关注项时每 10 秒一次，无关注项时每 15 秒一次。`status.paths` 将返回的状态收窄到至多 256 个相对路径，避免每次通过进程通道传递全量文件状态。离线服务内部的现有状态快照仍会生成完整徽标表，此版没有修改同步引擎。

## 边界及恢复

所有操作由绝对路径 `/Applications/Harborleaf.app/Contents/MacOS/harborleafctl` 接收 JSON stdin；无 shell、参数拼接、会话密钥或远端配置读取。`status` 只读返回允许的相对路径状态，不枚举 NFS 目录或下载内容。`selection()` 只访问内存缓存，内核挂载身份在后台使用 `getfsstat(MNT_NOWAIT)` 获取。

菜单冻结路径、模式、挂载 UUID／内核代际和时间。执行时重新核对，最长 30 秒；连接重挂、选择变化、过期或权限不符均停止，不改为操作新选择。确认之后和每项派发之前仍检查挂载代际。永久删除使用稳定操作 ID，折叠父子重叠选择；不自动重试。结果不确定时停止剩余项，显示已确认数量和操作 ID，请先核对。

Lua 回调绑定 VM 主状态，userdata 的 `__gc` 终止观察器，避免注册 coroutine 被回收或 VM 关闭后访问悬空指针；模态确认时不重入 Lua。CLI 使用私有、立即取消目录链接的输入输出文件和硬截止时间，超时先终止、再停止无响应的本进程子进程，保留“结果未确认”语义。

## 验证

`bash integrations/marta/test.sh` 运行 28 项选择及请求分批边界检查，以及真实 Lua 5.4 的 coroutine 回收、VM 关闭和无响应子进程截止时间测试。用 `uv run --no-project --with lupa python integrations/marta/plugin-tests.py` 运行 30 项 Lua 菜单契约测试。这些检查与真实 Marta 界面、服务内容核对分开记录，详见 [0.2.4 实机验收](../../docs/marta-0.2.4.md)。

官方依据：[插件教程](https://marta.sh/api/tutorials/your-first-marta-plugin/)、[菜单提供者](https://marta.sh/api/marta/ContextMenuItemProviderDeclaration.type/)、[当前选择](https://marta.sh/api/marta/ListModel.type/activeFiles/)、[状态文字](https://marta.sh/api/marta/PaneView.type/addStatusText/)、[弱上下文](https://marta.sh/api/marta/WeakActionContext.type/)、[Swift 互操作](https://marta.sh/api/tutorials/swift-interoperability/)。

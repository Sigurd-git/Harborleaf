# CloudMount 0.2.4：Marta 接入与本机验收

测试日期：2026-10-15；本机 Apple silicon，CloudMount 0.2.4 build 10，Marta 0.8.2 / API 2.2。Marta 从官方 `updates.marta.sh/release/Marta-0.8.2.dmg` 安装，磁盘映像校验、代码严格验证和 Gatekeeper 公证评估均通过。Marta 主程序 SHA256 为 `01451c6634abc444311b35ad03f8f9f3835dacfc0e5db24ff8938d9d03a7ac87`。

## 实现及边界

Marta 官方 Lua 菜单和窗格状态 API 加载独立 Swift 模块；没有修改 Marta 本体，没有二进制补丁或新增主程序权限。插件菜单包含使离线可用、仅在线、释放本地空间、永久删除、立即同步及状态详情，按钮无省略号。仅接受同一个已验证 CloudMount 挂载的本地选择；根目录和只读限制、菜单选择和挂载代际冻结、最长 30 秒及永久删除确认由两层共同检查。

Marta API 2.2 没有公开的逐行徽标或状态列接口。本版在窗格状态栏显示当前选择的在线、离线可用、下载、等待同步、冲突或错误；多选汇总并提供详情。**这不等于 Finder 式每行徽标。** Finder 的原有图标和菜单独立保留。

Marta 原有 Move to Trash / Delete 由它自己处理，CloudMount 插件只追加菜单。CloudMount 文件使用插件的“永久删除”可获得确认、操作 ID、不确定结果提示和保护。没有启用回收站；没有移除 Sheru，Sheru 新功能及重复侧栏入口修复按用户决定暂停。

## 验收方式

使用匿名回环 WebDAV、专属测试目录和独立持久卷，不向用户连接写入测试数据。测试卷 UUID 为 `18532242-7280-48E9-8BFF-624CA57E8632`，挂载到 `~/CloudMount/Marta 集成验证-185322`；未写入用户连接列表或 Keychain。

| 检查 | 实际证据 |
| --- | --- |
| Marta 加载 | 官方原生列表中出现中文插件菜单，状态栏实时显示当前选择。 |
| 使离线可用 | 在 Marta 右键 `offline.txt` 固定，SQLite pins 存在、complete=1，挂载读取与远端 SHA256 一致；状态栏显示已离线可用。 |
| 仅在线及释放空间 | 两次真实菜单操作后 pins=0、complete=0，远端文件保留；状态栏显示仅在线。 |
| 待同步及恢复上传 | 通过测试夹具暂停同步，在测试 NFS 文件中写入，服务排队 2 项；Marta 显示等待同步。恢复后普通修改上传，逐字节核对远端内容。 |
| 真实冲突 | 暂停时同时修改本地和回环远端，恢复同步后冲突数为 1，原路径保留远端内容，本地修改进入唯一冲突副本；Marta 显示同步冲突。 |
| 主连接 | 仅查询 MSTE 的状态和文件，未改变其固定规则、文件或删除策略。 |

最终插件重装后，在 Marta 中固定了限速 512 KiB/s 的 5.2 MB 测试文件，状态从“正在下载”变为“已离线可用”，完整内容 SHA256 与远端一致。递归固定带中文、空格的目录，含引号的子文件完整下载且内容相同。当前目录背景菜单没有永久删除；普通本地目录没有 CloudMount 菜单或状态文字。七项多选详情实际显示三个仅在线、两个冲突、两个已离线可用。

永久删除 GUI 确认明确提示不可撤销，默认取消；实际取消后文件保留。随后用测试 CLI 和稳定操作 ID 删除同一独立测试文件，挂载与远端均不存在，回收列表为空。GUI 未点击最终删除按钮，不能把 CLI 验证描述成 GUI 已完成不可逆删除。

界面回归发现 `martax.alert` 路径没有实际打开详情，已改为原生 `NSAlert`，与删除确认共同通过原生调用保护，避免计时器重入 Lua。修复后的最终模块已实际打开单文件及七项多选详情。`Go → Favorites` 中只有一个 CloudMount 收藏，并可进入真实 MSTE 挂载；README.md 显示已离线可用。Marta 内置终端执行 `pwd` 返回测试卷路径，终端通过本地挂载操作文件，不自动成为远程 SSH shell。本机 fish 出现 Marta 终端缺少 Primary Device Attribute 响应的兼容提示，但命令已正常执行；未修改用户 fish 配置、字体或 shell。

完整 Swift 单元测试 75 项（1 项跳过、0 失败）；28 项原生策略检查、Lua VM 生命周期／子进程硬截止时间检查、30 项 Lua 菜单契约检查均通过。测试挂载已正常卸载，回环 WebDAV 服务已停止；主连接状态为在线、待同步／上传／错误／冲突均为 0，原有 SSH master PID 7402 仍运行。细项记录在 `validation-marta-0.2.4.json`。

## 性能及故障边界

主线程选择／菜单和 0.5 秒状态文字回调只读内存，不调用 CLI、遍历目录或访问远端。后台有关注项时每 2 秒取关注路径状态；挂载发现每 10 秒，无关注项时每 15 秒。CLI `status` 的可选 `paths` 只返回所需状态，允许相对路径和六个已知状态；错误、诊断、令牌及远端配置不进入插件快照。

当前 MSTE 987 个状态项的单次测量：全量 JSON 61,670 字节、56.44 ms；只查 README.md 为 314 字节、35.42 ms。这是本机两次请求的观测，**不是 P95 或网络吞吐基准**。离线服务内部仍生成原有完整快照；没有据此声称服务全量状态计算已消除。

同步服务 SHA256 保持 `80eb719d4626dc70c8de213ffa5ba99a96a73e6d107303805f8e53b7cc3a6c50`，与 0.2.2 / 0.2.3 的性能及故障验收版本一致；本轮未重跑高延迟协议矩阵。OpenSSH master 在更新前为 PID 7402，保留外部 ControlMaster 及隧道，更新后再次核对。

Lua observer 绑定 VM 主线程及 userdata 生命周期；测试实际回收注册用 coroutine、关闭有计时器的 VM 并继续运行主循环，未访问已关闭状态。模态操作中停止重入 Lua。CLI 输出使用私有、立即取消目录链接的文件，子进程超时先终止、无响应则强制停止该自有子进程；测试用忽略 SIGTERM 的独立进程确认硬截止时间小于 1 秒。永久删除响应不确定时停止剩余操作、保留操作 ID，不自动重试。

## 构建、安装及恢复

`bash integrations/marta/build.sh` 构建 `dist/Marta-CloudMount`，`bash integrations/marta/test.sh` 运行选择策略及原生 Lua 生命周期／超时检查。Lua 菜单契约测试另存为 `integrations/marta/plugin-tests.py`。Swift 测试及真实 GUI、协议内容校验分别记录，不把契约模拟当作实机验收。

更新 CloudMount 前正常退出，确认服务和 NFS 正常卸载；0.2.3 备份在 `dist/CloudMount-before-Marta-0.2.4.app`，缓存、UUID 和挂载路径保留。插件正常退出 Marta 后安装，旧版插件保存在 `~/Library/Application Support/CloudMount/Marta-backups/`。Marta 主程序保持官方签名及公证；卸载插件只需退出后移走 `Plugins/cloudmount` 目录。

官网与接口：[Marta 下载](https://marta.sh/download/)、[菜单 API](https://marta.sh/api/marta/ContextMenuItemProviderDeclaration.type/)、[状态栏 API](https://marta.sh/api/marta/PaneView.type/)、[Swift 插件教程](https://marta.sh/api/tutorials/swift-interoperability/)。

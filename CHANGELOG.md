# 更新日志

版本按时间倒序排列。每版的详细验收记录保存在 GitHub 仓库，下面的记录链接都指向那里，需要仓库访问权限。安装包只带本文件、README、使用指南和排错说明。

所有版本都只在 Apple Silicon 上构建和验收。各版记录的系统环境以记录正文为准。Intel 和 macOS 14 至 26 尚未实机验收。

## 未发布

### 变化

- 移除 Sheru 文件管理器的连接器、原生桥接和设置里的兼容检查。最后一个带 Sheru 支持的版本保留在仓库的 `archive/sheru` 分支。命令行工具 `cloudmountctl` 保留。
- Finder 里的文件夹现在会反映里面的内容。文件夹内有文件等待上传、上传出错或有冲突时，这个文件夹和它的上级文件夹都显示对应图标，全部同步完才恢复原状。
- Finder 状态图标换成与原 Sheru 桥接一致的符号样式，刷新间隔从 2 秒缩短到 1 秒。
- CloudMount 没有在运行超过一分钟时，Finder 清除状态图标，右键菜单的操作变灰并说明原因，不再显示过期的「已离线可用」。
- Finder 右键菜单顶部显示所选文件的当前状态。选中整个连接时显示连接状态，例如「已挂载 · 3 项等待上传」。
- 「设置」显示 Finder 扩展有没有启用，并可以直接打开系统的扩展管理界面。

## 0.2.16（build 22）预发布

GitHub 预发布提供 Apple Silicon 本机试用包，使用 ad hoc 签名，未经 Apple 公证。

### 变化

- 未挂载且没有活动会话的连接可直接删除，无需连接服务器或确认待同步队列。删除时可保留本机缓存和待同步修改，或将该连接的本机缓存移到废纸篓。
- 连接详情按实际情况分别提示。保存成功后排队显示「已保存在本机，等待同步。」，等待上传回执显示「正在确认服务器是否已收到文件。应用会自动核验。」，自动重试显示「本机修改等待自动重试。」。这三种情况应用自行处理，不再计入需要处理的故障。
- 主动暂停与 SSH 目标变化分开说明。主动暂停显示「已暂停上传，本地仍可保存已完整缓存的文件。」。SSH 目标变化显示「已下载文件仍可打开，暂时无法保存到原位置。」并提供「查看恢复选项」。
- 「离线内容」区显示「已准备 8 / 10，2 项等待联网」这样的进度，可以展开查看尚未就绪的项目。新增「查看文件状态…」，同时回答本机有没有完整内容和是否已同步。
- 新增恢复页。它列出完整缓存、待同步、冲突和未就绪的数量，提供「导出未同步修改到本机…」「原 SSH 目标已恢复，重试」和「验证原共享目录…」。冲突项显示原位置和本地冲突副本各自的路径、大小和时间，可以在 Finder 中显示两个位置。
- 连接编辑器底部新增「测试连接」。它只读取远端目录，失败时指出问题出在认证、主机信任、远端目录、网络还是本地服务启动。
- 本机保存未能提交时用红色提示「保存未完成」并给出另存或释放空间的办法。本地空间不足时显示还需释放多少，并提供「管理缓存」。
- 退出前先检查全部卷是否被占用。任何一个卷被占用时取消退出，所有挂载保持可用。退出中途失败时，恢复此次退出前已挂载的连接。
- 应用内的「排错说明」打开随应用安装的排错文档。
- 文档改为四个入口。README 只保留用途、版本状态和入口，新增跨版本的 [使用指南](docs/guide.md) 和 [按提示排错](docs/troubleshooting.md)，历版变化移到本文件。开发者材料汇总到 [技术索引](https://github.com/Sigurd-git/cloudmount/blob/main/docs/technical-index.md)。
- 版本号统一由 `release.json` 提供。构建清单记录提交、工具链、架构和每个可执行文件的最低系统。本机试用包的文件名带 `-local` 后缀，校验文件使用相对文件名。安装包内的文档减为四份，打包时检查相对链接。

### 实测记录

2026 年 11 月 19 日，Apple Silicon，macOS 27.0.1。

- 两个 NFS 卷同时挂载，其中一个被占用时退出被阻止，两个卷都保持挂载。
- 隔离的 WebDAV 测试连接断网后，Finder 预览栏显示 `.ai` 文件的页面内容。离线保存成功，真实重连后修改写回服务器。
- 本机 OpenSSH 检查 29 项通过，包含真实身份暂停时把未同步修改导出到本机、身份暂停期间对两端目标的保护，以及用 0.2.15 备份做的回退验证。
- 保持 Mac 联网时，在实际安装的应用中移除未挂载的 SFTP 连接。读回确认缓存已移入废纸篓，内容与备份一致，另一条连接已恢复挂载和同步。
- 部署目标为 macOS 14.0。各可执行文件的 Mach-O 最低系统标记不高于 14.0，由构建清单逐个核对。

### 尚待验收

| 项目 | 状态 |
| --- | --- |
| 在干净的用户账号上从安装包安装 | 待验 |
| macOS 14 至 26 | 待实机验收 |
| Developer ID 签名和 Apple 公证的正式包 | 待完成 |
| Sheru 原生桥接的图形界面 | 本版待验 |
| Intel | 未验证，不在支持范围内 |

### 已知限制

- Sheru 原生桥接版本为 0.2.15，只适配官方 Apple Silicon Sheru 0.1.17。
- 更新前保留的旧应用只能恢复程序本身，连接数据的备份办法见 [使用指南](docs/guide.md#data)。

## 0.2.15（build 21）2026-11-17

SSH 目标变化导致同步暂停时，已完整缓存的文件仍可在 Sheru 中打开、预览和显示缩略图。暂停期间可以对冲突选择「保留远端」或「保留双方」。验证原共享目录时，暂停期间在服务器上更新过且本机没有修改的文件会采用新版本并重新下载。记录见 [0.2.15 身份暂停时的离线访问](https://github.com/Sigurd-git/cloudmount/blob/main/docs/offline-identity-blocked-0.2.15.md)。

## 0.2.14（build 20）2026-10-26

计算节点更换而共享目录不变时，可以在核验已缓存内容后接受新节点并挂回原路径。修复身份不匹配时「继续同步」误报成功的问题。记录见 [0.2.14 共享目录恢复](https://github.com/Sigurd-git/cloudmount/blob/main/docs/shared-directory-recovery-0.2.14.md)。

## 0.2.13（build 19）2026-10-15

Sheru 原生视图支持跨连接拖放复制、本地文件和文件夹拖入、Option 拖放复制和图标视图拖放。新建文件和文件夹遇到重名时自动编号。该记录写明真实鼠标拖放和安装后验证当时尚未完成。记录见 [0.2.13 拖放与自动编号](https://github.com/Sigurd-git/cloudmount/blob/main/docs/file-operations-0.2.13.md)。

## 0.2.12（build 18）2026-10-15

Sheru 中新建文件和文件夹后保持目录展开，支持同一连接内拖动移动，粘贴绑定到发起时的目录，新增 Copy Path 和 Reveal in Finder。记录见 [0.2.12 文件操作验收](https://github.com/Sigurd-git/cloudmount/blob/main/docs/finder-actions-0.2.12.md)。

## 0.2.11（build 17）2026-10-15

Sheru 中 Quick Look 预览时方向键跟随列表选择，关闭预览后恢复焦点，Command-Down 打开所选项目。重命名、粘贴和复制后恢复展开状态、选择和滚动位置。记录见 [0.2.11 Finder 行为兼容表](https://github.com/Sigurd-git/cloudmount/blob/main/docs/finder-behavior-0.2.11.md)。

## 0.2.10（build 16）2026-10-15

卸载失败时列出占用卷的程序和处理办法，修复「重试退出」无响应的问题。普通卸载失败时保留服务、会话和离线内容。记录见 [0.2.10 安全退出与卷占用诊断](https://github.com/Sigurd-git/cloudmount/blob/main/docs/unmount-0.2.10.md)。

## 0.2.9（build 15）2026-10-15

Sheru 原生视图为完整缓存的 `.ai` 文件显示内容缩略图，支持空格 Quick Look、打开方式和把文件夹拖入 Favorites。记录见 [0.2.9 内容预览与打开方式](https://github.com/Sigurd-git/cloudmount/blob/main/docs/thumbnails-0.2.9.md)。

## 0.2.8（build 14）2026-10-15

Sheru 中双击、Open 和 Command-O 直接打开挂载目录里的原文件。`.ai` 交给 VectorCraft 原位编辑，其他文件使用系统默认应用。记录见 [0.2.8 直接打开与原位编辑](https://github.com/Sigurd-git/cloudmount/blob/main/docs/local-open-0.2.8.md)。

## 0.2.7（build 13）2026-10-15

连接可以单独设置挂载名称和本地挂载目录，新连接默认使用 `~/CloudMount/挂载名称`。Sheru 中新增文件夹收藏和 Command-Backspace 永久删除，删除后保持目录展开。记录见 [0.2.7 收藏、删除与自定义挂载](https://github.com/Sigurd-git/cloudmount/blob/main/docs/usability-0.2.7.md)。

## 0.2.6（build 12）2026-10-15

提高小文件写回并发和大文件分段读取的速度。Sheru 状态图标改由一个常驻进程订阅状态变化。本版完成了 36 项故障恢复验收，服务性能和故障证据以这份记录为准。记录见 [0.2.6 同步、读取与状态订阅](https://github.com/Sigurd-git/cloudmount/blob/main/docs/optimization-0.2.6.md)。

## 0.2.5（build 11）2026-10-15

Sheru 原生列表和图标视图在文件旁显示离线与同步状态图标，侧栏只保留一个 CloudMount 入口。Marta 插件不再随包分发。记录见 [0.2.5 原生状态徽标](https://github.com/Sigurd-git/cloudmount/blob/main/docs/sheru-badges-0.2.5.md)。

## 0.2.4（build 10）2026-10-15

增加 Marta 文件管理器插件。按后来的决定，0.2.5 起回到 Sheru 原生模式，这份记录仅作历史资料。记录见 [0.2.4 Marta 接入](https://github.com/Sigurd-git/cloudmount/blob/main/docs/marta-0.2.4.md)。

## 0.2.3（build 9）2026-10-15

Sheru 原生右键菜单增加「使离线可用」「仅在线」「释放本地空间」和「永久删除」，通过只适配官方 Sheru 0.1.17 的本机兼容桥接实现。记录见 [0.2.3 原生菜单与离线设置](https://github.com/Sigurd-git/cloudmount/blob/main/docs/sheru-native-0.2.3.md)。

## 0.2.2（build 7 与 build 8）2026-10-14

改善高延迟 SFTP 的首次读取和目录列举延迟，加入 WebDAV 小文件优化。记录见 [0.2.2 性能验收](https://github.com/Sigurd-git/cloudmount/blob/main/docs/optimization-0.2.2.md) 和 [0.2.2 故障恢复验收](https://github.com/Sigurd-git/cloudmount/blob/main/docs/validation-faults-0.2.2.md)。

## 0.2.1（build 5 与 build 6）2026-10-14

所有连接的删除改为永久删除，不再新建回收记录，旧版回收内容保留并可恢复。修复 Finder 扩展的图标和菜单。记录见 [永久删除验证](https://github.com/Sigurd-git/cloudmount/blob/main/docs/permanent-delete-0.2.1.md)、[Finder 修复](https://github.com/Sigurd-git/cloudmount/blob/main/docs/finder-optimization-0.2.1.md)、[0.2.1 变更与验证](https://github.com/Sigurd-git/cloudmount/blob/main/docs/optimization-0.2.1.md) 和 [回收站调查](https://github.com/Sigurd-git/cloudmount/blob/main/docs/trash-compatibility-0.2.1.md)。

## 0.2.0 2026-10-14

引入持久离线文件层。固定的文件和文件夹下载到本机，断网时可以读写，修改进入跨重启保留的同步队列，冲突时保留双方。旧连接在安全卸载后迁移。记录见 [0.2.0 验证记录](https://github.com/Sigurd-git/cloudmount/blob/main/docs/validation-0.2.md) 和 [0.2 迁移说明](https://github.com/Sigurd-git/cloudmount/blob/main/docs/migration-0.2.md)。

## 0.1.1 2026-10-14

首个本机验收版本，提供 WebDAV、FTP 和 SFTP 的在线挂载、本地缓存和批量上传。记录见 [0.1.1 本机验收](https://github.com/Sigurd-git/cloudmount/blob/main/docs/validation.md)。

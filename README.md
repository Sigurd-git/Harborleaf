# CloudMount 0.2

原生 macOS 远端磁盘应用，只提供 **WebDAV、FTP / FTPS、SFTP**。当前源码版本为 **0.2.13（build 19）**：增加跨连接拖放复制、本地文件和文件夹拖入、Option 拖放复制及图标视图拖放；新建文件和文件夹遇到重名自动编号。保留快速导航后的粘贴目标保护、Copy Path、Reveal in Finder 和目录状态恢复。保留 Quick Look 方向键联动、关闭后的焦点恢复及 Command-Down 打开。保留卷占用诊断和重试退出。Sheru 原生视图显示 `.ai` 内容缩略图，支持空格 Quick Look、多文件预览、所有普通文件原位打开、打开方式和文件夹拖入 Favorites。`.ai` 默认交给 VectorCraft；其他文件使用系统默认应用。保留自定义挂载位置、离线读写、同步图标、快捷永久删除和目录展开状态。见 [0.2.13 拖放与自动编号](docs/file-operations-0.2.13.md)、[0.2.12 文件操作验收](docs/finder-actions-0.2.12.md)、[0.2.11 Finder 行为验收与限制](docs/finder-behavior-0.2.11.md)、[0.2.10 退出修复](docs/unmount-0.2.10.md) 和 [0.2.9 使用与验收](docs/thumbnails-0.2.9.md)。

界面使用 SwiftUI，文件访问使用 macOS 系统 NFS。Go 服务将目录、稳定文件 ID、内容范围、增量修改日志、固定规则和同步操作保存在 SQLite WAL 和本地内容库中，提交本地数据后才确认保存成功。FTP / SFTP 使用固定 rclone 1.75.2 后端；WebDAV 使用支持 ETag 和条件请求的适配层。无需 macFUSE。

## 使用与离线操作

新建连接后填写协议、地址和认证信息。WebDAV 地址包含服务根目录，例如 `https://example.com/dav/`；FTP / SFTP 的目录使用独立输入栏。SFTP 默认使用本机 OpenSSH。首次连接需要联网取得目录基线。

“本地挂载”可单独设置挂载名称和完整本地目录。新连接默认使用 `~/CloudMount/挂载名称`，不追加随机后缀；名称重复或路径重叠会明确提示。自定义位置必须是专用空目录，或只缺最后一级且父目录已存在。旧连接保留原路径；要修改现有连接，先正常推出，再编辑挂载设置，下次挂载生效。连接 UUID、缓存及待同步任务保留。

在应用中选择“选择文件或文件夹并使其离线可用”，或在 Finder、已安装本机兼容桥接的 Sheru 原生视图中右键选择“使离线可用”。文件夹递归枚举和下载，所需目录和内容全部准备完成后才显示“已离线可用”。固定规则跨重启保留，联网后继续下载新增内容。大文件按需分段读取并流式落盘；首版允许**完整下载的已有文件**离线编辑。

SFTP、FTP 和缺少强 ETag 的 WebDAV 在大文件连续读取时保持同一远端句柄。首个 1 MiB 持久保存并核验后即可返回前台，之后按有界窗口流式落盘，适用于超过 64 MiB 的文件；首次从非零位置读取只获取该位置附近的窗口，不下载跳过的前缀。只有从头到尾完成一致性核验后才标记为完整文件，已提交分段可在断网和服务重启后读取。SFTP 在服务器明确支持时协商较大数据包，每文件在途数据不超过 4 MiB；未知服务器保留兼容参数。

已初始化的连接可以断网启动。已缓存目录继续显示，完整文件可以离线打开、编辑、新建、重命名和删除，恢复联网后自动同步。未知目录和缺少的数据返回“需要联网”，不会显示为空目录。暂停同步阻止新任务派发，本地编辑仍可保存；已派发任务完成或进入结果核验。小文件写回按服务负载自动调整并发，WebDAV 的 429／503 与 Retry-After 对全部请求共享退避，前台读取和保存优先。支持 RFC 6578 的 WebDAV 目录持久保存同步令牌，只合并变更；不支持时退回完整列举，令牌失效时重新建立基线。

“仅在线”取消项目自身的固定规则，保留独立固定的子项。“释放本地空间”保留目录记录，保护固定文件、待同步修改、冲突副本和正在使用的文件。每连接默认缓存目标 20 GiB，最低空闲空间 2 GiB；固定内容可以超过缓存目标，空间不足会暂停新增下载并显示原因。

正常退出先卸载，再持久化本地日志与队列。离线引擎的待同步任务留到下次启动；文件占用或本地提交失败会阻止安全退出。旧引擎仍需排空远端写回后退出和迁移。

批量上传将所选目录的**内容**导入当前连接根目录，单个文件使用原文件名。每个导入文件进入同一持久队列。中途退出时已导入文件保留，尚未复制的源文件需要重新选择；源文件和远端额外文件不会被删除。

## 冲突与版本检查

默认上传前检查远端变化，冲突保留双方，正常覆盖不另存整份远端备份。WebDAV 优先使用强 ETag 和条件提交。FTP / SFTP 使用元数据；缺少可靠版本标记时，不超过 1 MiB 的已有文件还会读取内容计算哈希，大文件使用大小和修改时间。

| 变化 | 默认处理 |
| --- | --- |
| 本地和远端均修改 | 原路径保留远端，本地修改保存为同目录冲突副本 |
| 本地修改、远端删除 | 原路径保持删除，本地修改保存为冲突副本 |
| 本地删除、远端修改 | 取消远端删除，恢复远端条目并提示 |
| 重命名目标已存在 | 保留远端目标，本地版本使用冲突名称 |
| 删除目录时远端新增或修改 | 暂停目录删除，保留远端内容 |

冲突名称包含持久操作 ID，重试不重复生成。文件可以确认保留双方、采用远端或重新提交本地副本；目录冲突首版支持保留双方／确认远端，不能一键覆盖远端目录。

FTP / SFTP 和不支持条件请求的 WebDAV 仍有检查与提交之间的竞争窗口，界面会显示。SFTP 上传先写同目录临时文件，再使用服务器的 `posix-rename@openssh.com` 提交；缺少该能力时拒绝写回，正常浏览仍可用。协议细节见 [remote 契约](Engine/internal/remote/README.md)。

## 本机 SSH config 与 master

选择“本机 OpenSSH”，填写日常 `ssh` 使用的别名。SSH config 和 ControlPath 可以留空；系统 `/usr/bin/ssh` 读取 `~/.ssh/config` 和系统配置，处理 Host、Include、Match、账户、端口、密钥、证书、ProxyJump、ProxyCommand、agent 和 UseKeychain。

已有 master 的 ControlPath 与配置一致时，子系统直接复用；也可填写配置之外的 socket 路径。应用不改写 SSH 配置，卸载只关闭自身子系统，不向 master 发送 `-O exit`，已有隧道继续保留。

后台使用 `BatchMode=yes` 和 `StrictHostKeyChecking=yes`。首次使用先在终端通过相同别名／配置核对主机身份；加密密钥须先解锁到 agent 或既有钥匙串。跳板机的认证与信任也应预先配置。远端目录留空使用登录账户主目录，填写 `/` 使用文件系统根目录。

有效目标、账户、根目录或 SSH 身份设置改变时，旧离线任务暂停回放。已有存储的连接不能直接切换身份或只读策略，需新建连接。高并发需要服务器允许足够的 SFTP 会话，“均衡”模式可以降低会话压力。

## Finder、启动和通知

Finder Sync 提供“使离线可用”“仅在线”“释放本地空间”“立即同步”和“永久删除…”菜单，以及就绪、下载、在线、待同步、冲突和错误图标。扩展只读取共享状态快照、排队命令，不在图标回调中访问服务器。

本机 ad hoc 签名可加载扩展，普通 Finder 已验证六种状态图标和实时更新。用户授权停用 iRightMenu Pro 与微信输入法的 Finder 扩展以优先显示 CloudMount 状态；输入法本身保持运行。见 [Finder 验证记录](docs/finder-optimization-0.2.1.md)。

登录启动默认关闭。自动连接沿用各连接设置，已连接服务断线后退避重连，手动推出后停止重连。通知按连接合并报告完成、失败、冲突和空间不足，应用偏好与系统通知授权分别显示。

## 数据与迁移

配置、会话和缓存位于 `~/Library/Application Support/CloudMount/`。新引擎使用 `Offline/<UUID>/`，旧 `Cache/<UUID>/` 保留用于恢复。密码和私钥口令保存在 macOS 钥匙串。配置经私有、取消链接的标准输入传入，不放在命令行或日志中。控制接口仅监听回环并使用随机令牌。NFS 数据端口仅监听回环，但 NFS 本身不提供本机多用户之间的严格权限隔离。

新连接默认使用离线引擎。旧连接在安全卸载、脏缓存排空和首次在线初始化后迁移，保留 UUID 和 Finder 路径；条件未满足时继续使用旧服务。旧稀疏缓存不当作完整离线内容导入。见 [0.2 迁移说明](docs/migration-0.2.md)。

## 构建与验证

需要 Xcode / Swift 6、Go（CGO / SQLite）和 macOS 14 或更新版本。Python 仅供测试，用 `uv sync` 管理；应用不依赖 Python。

```sh
bash scripts/build-app.sh
bash scripts/package-release.sh
```

构建校验官方固定 rclone 的 SHA256，生成主应用、离线服务和 Finder 扩展，默认对本机架构作 ad hoc 签名。`CLOUDMOUNT_SIGN_IDENTITY` 可指定现有签名身份，对外分发仍需开发者签名与公证。当前仅验证本机 Apple Silicon 运行。

```sh
swift test
cd Engine
go test ./...
go test -race ./internal/store ./internal/nfsserver
go vet ./...
cd ..
uv run python scripts/validate-offline.py --kind all --files 32 --cold-files 32
uv run python scripts/validate-offline.py --kind webdav --files 4096 --cold-files 4096
swift run cloudmount-ssh-check --offline-engine --many-small-files
uv run python scripts/validate-offline-faults.py --run --binary "$PWD/dist/CloudMount.app/Contents/Resources/cloudmount-service"
```

测试使用独立回环服务器、测试账户、密钥和 `.test-work/` 目录。0.2.2 分别测量 20／80 ms TCP 往返延迟与服务器逐操作延迟，核对在线、断网重启和恢复同步后的内容及目录。当前结果、性能门槛和限制见 [0.2.6 实测](docs/optimization-0.2.6.md)；此前版本见 [0.2.2 实测](docs/optimization-0.2.2.md)。

调查见 [源应用调查](docs/investigation.md)，服务接口见 [离线服务契约](docs/offline-service-contract.md)，第三方材料见 [许可证清单](docs/third-party-licenses.md)。本版使用与安装结果见 [0.2.8 验证记录](docs/local-open-0.2.8.md) 和 [脱敏验收数据](docs/validation-local-open-0.2.8.json)；服务性能与故障证据保留在 [0.2.6 验证记录](docs/optimization-0.2.6.md)。


## 删除与文件管理器

所有连接采用永久删除，不新建 CloudMount 回收记录。Finder 右键选择“永久删除…”后确认。离线删除会持久排队，联网后同步；远端变动仍触发冲突保护。旧版本的回收内容保留，存在旧记录时才显示“旧版回收记录”恢复面板；读取失败时显示错误及刷新入口，正常且无记录时隐藏。

Sheru 0.1.17 的本机兼容桥接在原生列表和图标视图的文件图标旁显示仅在线、已离线可用、下载中、同步中或等待同步、冲突及错误。通过单个常驻本机进程订阅可见文件的状态变化，后台和不可见窗口降低扫描频率；未知状态显示灰色问号；不修改文件图标或扩展属性。右键提供“使离线可用”“仅在线”“释放本地空间”“永久删除”，普通本地文件保持原菜单。侧栏只显示一个 CloudMount，进入后选择连接；不再额外枚举每个连接。见 [Sheru 安装与验证](integrations/sheru/README.md)。

CloudMount 文件夹的右键菜单提供“添加到个人收藏”及“从个人收藏移除”，使用 Sheru 原生 Favorites，重启后保留。收藏记录跟随连接 UUID，在明确更改本地挂载位置后更新路径。Favorites 沿用 Sheru 的文件夹用途；普通文件仍从所在文件夹访问。在文件列表或图标视图中按 Cmd+Backspace 会弹出 CloudMount 永久删除确认；取消不会删除。删除后按稳定路径恢复原有父目录展开状态；仅在线、离线固定和释放缓存只更新徽标，不重建文件树。

按用户决定已回到 Sheru 原生模式，Marta 本机应用已移到废纸篓，配置及插件保留在 CloudMount 的备份目录。本版安装包不再附带 Marta 插件；原有集成源码和 0.2.4 记录留作历史资料。

# Harborleaf

[**访问官网 ↗**](https://harborleaf.foamy-spice-3305.chatgpt.site/zh/) · [下载 0.2.47](https://github.com/Sigurd-git/Harborleaf/releases/tag/v0.2.47) · [使用指南](docs/guide.md)

<a href="README.md"><img src="https://raw.githubusercontent.com/Sigurd-git/Harborleaf/main/docs/media/language.png" alt="English" width="102"></a>

Harborleaf 让 WebDAV、FTP、FTPS 和 SFTP 上的远端文件夹出现在 macOS 的 Finder、Linux 的文件管理器或 Windows x64 的资源管理器里。把需要的文件下载到本机，出门断网也能打开、编辑和保存。重新连上服务器后，修改会自动上传。

离线前请等文件完整下载。如果服务器地址与上次不同，Harborleaf 会暂停同步。你仍可打开已下载的文件，确认服务器并恢复同步后才能保存到原位置。

![暮色中的灯塔与海岸。Harborleaf 让远端文件在 Finder 靠岸。](https://raw.githubusercontent.com/Sigurd-git/Harborleaf/main/docs/media/hero.png)

macOS 提供 Swift 桌面应用与 Finder 扩展，Linux 提供 GTK 桌面应用与命令行客户端。Windows 桌面版使用 WinFsp 挂载盘符。三端共用 Go 离线引擎。按你的系统阅读 [macOS 指南](docs/guide.md)、[Linux 桌面指南](docs/linux-gui.md)、[Linux 命令行指南](docs/linux.md)或 [Windows x64 指南](docs/windows.md)。

## macOS 版演示

[![播放中文演示。画面依次展示连接设置、Finder、离线编辑、上传和合并预览。](https://raw.githubusercontent.com/Sigurd-git/Harborleaf/main/docs/media/harborleaf-demo.gif)](https://harborleaf.foamy-spice-3305.chatgpt.site/zh/?film=zh)

[**播放 macOS 中文影片（42 秒，4K，有声）**](https://harborleaf.foamy-spice-3305.chatgpt.site/zh/?film=zh) · [下载 MP4](https://raw.githubusercontent.com/Sigurd-git/Harborleaf/main/docs/media/harborleaf-demo.mp4) · [下载中文字幕](https://raw.githubusercontent.com/Sigurd-git/Harborleaf/main/docs/media/harborleaf-demo.vtt)

影片使用 macOS 应用和 Finder 的真实画面，展示连接、离线编辑、上传和核对合并稿。《潮汐卡农》电子版采用 120 BPM，合成器拨音奏出原曲动机，切分低音和轻电子鼓带出律动。作曲和录音均采用 CC0 授权。[试听电子版](docs/media/tide-canon.m4a) · [原版双声部乐谱（PDF）](docs/media/tide-canon.pdf) · [配乐源码与授权](scripts/demo/MUSIC.md)

### 复用本机的 SSH 配置

新建 SFTP 连接，选择使用本机已有的 SSH 设置，填入终端里已经能连通的别名，例如 `team-server`。Harborleaf 沿用账号、密钥、跳板机和已有的 SSH 主连接。

![macOS 连接设置使用本机的 SSH 别名 team-server 建立 SFTP 连接。](https://raw.githubusercontent.com/Sigurd-git/Harborleaf/main/docs/media/connection.png)

### 把文件夹留在 Finder

下图中的右键菜单和徽标需要已获授权的 Finder 扩展。0.2.47 预览版停用了这两项功能，仍可在 Finder 打开挂载目录，并在 Harborleaf 查看同步状态。

![macOS Finder 右键菜单示意，高亮「下载到这台 Mac，断网也能用」。](https://raw.githubusercontent.com/Sigurd-git/Harborleaf/main/docs/media/finder.png)

### 断网后继续编辑

已下载的文件可以照常打开、编辑和保存。修改先留在本机，传输队列会显示哪些文件正等待上传。恢复连接后，Harborleaf 自动上传。

![macOS 连接详情显示服务器暂时不可达，修改正在本机等待上传。](https://raw.githubusercontent.com/Sigurd-git/Harborleaf/main/docs/media/offline.png)

### 核对两边的修改，再决定是否合并

Harborleaf 会保留服务器版和本机版。如果需要协助，可以开启「AI 冲突建议」（默认关闭），用已登录的 Claude 或 ChatGPT 起草文本合并稿。预览稿保留了本机版的交付说明和服务器版新增的后续安排。确认保存后，本机原版仍作为单独的副本保留。

![macOS 的合并预览显示项目交接稿里的交付说明和后续安排。](https://raw.githubusercontent.com/Sigurd-git/Harborleaf/main/docs/media/conflict.png)

## 当前版本

| 项目 | 状态 |
| --- | --- |
| 版本 | [0.2.47（build 53）预发布](https://github.com/Sigurd-git/Harborleaf/releases/tag/v0.2.47) |
| 架构 | macOS 的发布目标为 Apple Silicon（arm64）。Linux 桌面版和命令行在 x86_64 上构建和测试。Windows 桌面版的发布目标为 x64（x86-64） |
| 系统 | 二进制的部署目标为 macOS 14.0。GitHub Actions 在 Apple Silicon 的 macOS 15 上验证候选安装包 |
| 获取方式 | [全部发行版本](https://github.com/Sigurd-git/Harborleaf/releases)提供 macOS 安装包、Linux 桌面版和命令行压缩包、Windows 便携 ZIP 及 SHA-256 校验文件 |
| 签名 | 本机构建和试用包使用 ad hoc 签名，未经 Apple 公证 |

每个版本改了什么、在什么环境验收过，见 [更新日志](CHANGELOG.md)。

## 从哪里开始

可在「设置 → 通用 → 语言」选择简体中文、English 或跟随系统。第一次使用请读 [使用指南](docs/guide.md)。它按安装、连接、确认文件已经下载完、暂停同步后编辑、继续同步后核对服务器的顺序走完全程。

| 你的情况 | 入口 |
| --- | --- |
| 想下载安装包 | [下载当前版本（macOS / Linux / Windows）](https://github.com/Sigurd-git/Harborleaf/releases/tag/v0.2.47) |
| 已经下载，需要安装步骤 | [macOS 安装指南](docs/guide.md#install-package) · [Linux 安装指南](docs/linux-gui.md#安装) · [Windows 安装指南](docs/windows.md#安装) |
| 有源码，想自己构建 | [构建 macOS](docs/guide.md#install-source) · [构建 Windows](docs/windows.md#设置与构建) |
| 已经在用旧版 | [从旧版更新](docs/guide.md#update) |
| 屏幕上出现了需要处理的提示 | [按提示排错](docs/troubleshooting.md) |

## 主要功能

- 支持 WebDAV、FTP / FTPS 和 SFTP。SFTP 可以直接使用本机 `~/.ssh/config` 里的别名、密钥、跳板机和已有的 SSH 主连接。
- 需要离线使用时，先确认文件已完整下载。断网时可以打开、编辑、新建、重命名和删除，修改先保存在这台 Mac 上，联网后自动上传。
- 这台 Mac 和服务器同时改了同一个文件时，两个版本都会保留。服务器上的版本留在原路径，这台 Mac 上的修改另存为同一个文件夹里的 `文件名 (Harborleaf 冲突 …)` 副本，由你选择留哪个。如果在「设置」中打开「两个版本内容完全一样时，自动处理」，Harborleaf 会先在这台 Mac 的废纸篓中保留一份相同副本，再从文件夹和服务器上移除多余的副本。这项设置默认关闭。
- 支持 Finder 扩展的授权构建提供右键菜单和文件状态徽标。
- 删除一律是永久删除，Harborleaf 不提供回收站。

在 Mac 上点「找微信附件」，可按文件名、路径、修改日期和本机是否缺失筛选。每台电脑只允许一个微信备份目标。多台电脑共用同一目录时，点「补回图库记录」查看其他电脑的附件。

在连接详情页可以备份微信、WhatsApp 附件以及 Codex、Claude Code 会话。备份运行时仍可在图库搜索和预览已核验的文件。macOS 支持定时备份和放回原位。支持 WebDAV、FTP、FTPS 和 SFTP。[附件归档指南](docs/attachment-archive.md)

## 从源码构建 macOS 应用

需要 Xcode 与 Swift 6、Go（CGO 与 SQLite，工具链版本固定在 `release.json`）和 [uv](https://docs.astral.sh/uv/)。应用本身不依赖 Python，Python 只用于构建清单和测试脚本。

```sh
uv sync --locked
bash scripts/build-app.sh
```

构建结果是 `dist/Harborleaf.app` 和 `dist/build-manifest.json`。设置 `HARBORLEAF_OUTPUT_DIR` 可以换一个输出目录。安装步骤见 [使用指南](docs/guide.md#install-source)。

制作 DMG 和 ZIP、签名、公证和发布验收属于维护者流程，见 [发布操作](https://github.com/Sigurd-git/Harborleaf/blob/main/docs/release.md)。

## 文档

macOS 安装包的 `Documentation` 文件夹提供中英文使用指南、排错指南、更新日志和 README。技术索引与许可证清单可在仓库中查阅。

| 文档 | 内容 |
| --- | --- |
| [使用指南](docs/guide.md) | 安装、连接、断网使用、更新、数据位置和备份 |
| [Linux 桌面指南](docs/linux-gui.md) · [命令行指南](docs/linux.md) | 安装、挂载、复用 SSH 设置、离线操作与文本合并 |
| [Windows x64 指南](docs/windows.md) | 安装、盘符、离线使用和冲突处理 |
| [按提示排错](docs/troubleshooting.md) | 按屏幕上的话查找原因、文件在哪里、下一步点什么 |
| [更新日志](CHANGELOG.md) | 各版本的变化、验收环境和已知限制 |
| 本文件 | 版本状态和入口 |
| [技术索引](https://github.com/Sigurd-git/Harborleaf/blob/main/docs/technical-index.md) | 实现概览、协议与服务契约、历版验收记录、开发者测试命令 |
| [第三方许可证清单](https://github.com/Sigurd-git/Harborleaf/blob/main/docs/third-party-licenses.md) | 许可证文本同时随应用安装在 `Harborleaf.app/Contents/Resources/ThirdPartyLicenses` |

## Star 历史

![Harborleaf 的 GitHub Star 累计曲线](https://raw.githubusercontent.com/Sigurd-git/Harborleaf/main/docs/star-history.svg)

曲线按加星日期累计当前有效的 Star。新增 Star 后自动更新，每天校正撤星。

## 参与开发与许可证

[开发与贡献指南](https://github.com/Sigurd-git/Harborleaf/blob/main/CONTRIBUTING.md)包含目录结构和各平台的测试命令。[安全报告说明](https://github.com/Sigurd-git/Harborleaf/blob/main/SECURITY.md)提供私下报告方式。Harborleaf 自有代码采用 [MIT 许可证](LICENSE)。第三方代码遵循各自附带的许可证。

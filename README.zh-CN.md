# Harborleaf

[**访问官网 ↗**](https://harborleaf.foamy-spice-3305.chatgpt.site/zh/) · [下载 0.2.22](https://github.com/Sigurd-git/Harborleaf/releases/tag/v0.2.22) · [使用指南](docs/guide.md)

<a href="README.md"><img src="https://raw.githubusercontent.com/Sigurd-git/Harborleaf/main/docs/media/language.png" alt="English" width="102"></a>

Harborleaf 让 WebDAV、FTP、FTPS 和 SFTP 上的远端文件夹出现在 macOS 的 Finder 或 Linux 的文件管理器里。把需要的文件下载到本机，出门断网也能打开、编辑和保存。重新连上服务器后，修改会自动上传。

离线前请等文件完整下载。如果服务器地址与上次不同，Harborleaf 会暂停同步。你仍可打开已下载的文件，确认服务器并恢复同步后才能保存到原位置。

![暮色中的灯塔与海岸。Harborleaf 让远端文件在 Finder 靠岸。](https://raw.githubusercontent.com/Sigurd-git/Harborleaf/main/docs/media/hero.png)

macOS 提供 Swift 桌面应用与 Finder 扩展，Linux 提供 GTK 桌面应用与命令行客户端。两端共用 Go 离线引擎和 NFSv3。按你的系统阅读[macOS 指南](docs/guide.md)、[Linux 桌面指南](docs/linux-gui.md)或[Linux 命令行指南](docs/linux.md)。

## 演示

[![播放中文演示。画面依次展示连接设置、Finder、离线编辑、上传和合并预览。](https://raw.githubusercontent.com/Sigurd-git/Harborleaf/main/docs/media/harborleaf-demo.gif)](https://harborleaf.foamy-spice-3305.chatgpt.site/zh/?film=zh)

[**播放中文影片（42 秒，4K，有声）**](https://harborleaf.foamy-spice-3305.chatgpt.site/zh/?film=zh) · [下载 MP4](https://raw.githubusercontent.com/Sigurd-git/Harborleaf/main/docs/media/harborleaf-demo.mp4) · [下载中文字幕](https://raw.githubusercontent.com/Sigurd-git/Harborleaf/main/docs/media/harborleaf-demo.vtt)

影片用 Linux 桌面版的实际界面和 macOS Finder 菜单节选，演示一份研究笔记从离线修改到同步、再到合并的过程。原创配乐《潮汐卡农》由毛毡钢琴音色领奏，木管音色晚一小节以低八度追奏。作曲和录音均采用 CC0 授权。[试听卡农](https://harborleaf.foamy-spice-3305.chatgpt.site/assets/tide-canon.m4a) · [双声部乐谱（PDF）](https://harborleaf.foamy-spice-3305.chatgpt.site/assets/tide-canon.pdf) · [配乐源码与授权](https://github.com/Sigurd-git/Harborleaf/blob/main/scripts/demo/MUSIC.md)

### 复用本机的 SSH 配置

新建 SFTP 连接，选择使用本机已有的 SSH 设置，填入终端里已经能连通的别名，例如 `lab-server`。Harborleaf 沿用账号、密钥、跳板机和已有的 SSH 主连接。

![Linux 桌面版连接设置。SFTP 连接使用本机的 SSH 别名 lab-server。](https://raw.githubusercontent.com/Sigurd-git/Harborleaf/main/docs/media/connection.png)

### 把文件夹留在 Finder

右键点文件或文件夹，选择「下载到这台 Mac，断网也能用」。文件旁的图标显示下载与上传状态。等下载完成，再带电脑出门。

![Finder 菜单节选，高亮「下载到这台 Mac，断网也能用」。](https://raw.githubusercontent.com/Sigurd-git/Harborleaf/main/docs/media/finder.png)

### 断网后继续编辑

已下载的文件可以照常打开、编辑和保存。修改先留在本机，传输队列会显示哪些文件正等待上传。恢复连接后，Harborleaf 自动上传。

![Linux 桌面版传输队列。断网期间修改的 methods.md 正在等待上传。](https://raw.githubusercontent.com/Sigurd-git/Harborleaf/main/docs/media/offline.png)

### 核对两边的修改，再决定是否合并

Harborleaf 会保留服务器版和本机版。如果需要协助，可以开启「AI 冲突建议」（默认关闭），用已登录的 Claude 或 ChatGPT 起草文本合并稿。预览稿保留了本机版的采样率和服务器版新增的统计方法。确认保存后，本机原版仍作为单独的副本保留。

![Linux 桌面版合并预览。可查看合并稿、服务器版和本机版，核对采样率与统计方法。](https://raw.githubusercontent.com/Sigurd-git/Harborleaf/main/docs/media/conflict.png)

## 当前版本

| 项目 | 状态 |
| --- | --- |
| 版本 | [0.2.22（build 28）预发布](https://github.com/Sigurd-git/Harborleaf/releases/tag/v0.2.22) |
| 架构 | macOS 的发布目标为 Apple Silicon（arm64）。Linux 桌面版和命令行在 x86_64 上构建和测试 |
| 系统 | 二进制的部署目标为 macOS 14.0。GitHub Actions 在 Apple Silicon 的 macOS 15 上验证候选安装包 |
| 获取方式 | [全部发行版本](https://github.com/Sigurd-git/Harborleaf/releases)提供 macOS 安装包、Linux 桌面版和命令行压缩包及 SHA-256 校验文件 |
| 签名 | 本机构建和试用包使用 ad hoc 签名，未经 Apple 公证 |

每个版本改了什么、在什么环境验收过，见 [更新日志](CHANGELOG.md)。

## 从哪里开始

可在「设置 → 通用 → 语言」选择简体中文、English 或跟随系统。第一次使用请读 [使用指南](docs/guide.md)。它按安装、连接、确认文件已经下载完、暂停同步后编辑、继续同步后核对服务器的顺序走完全程。

| 你的情况 | 入口 |
| --- | --- |
| 想下载安装包 | [下载当前版本（macOS / Linux）](https://github.com/Sigurd-git/Harborleaf/releases/tag/v0.2.22) |
| 已经下载，需要安装步骤 | [macOS 安装指南](docs/guide.md#install-package) · [Linux 安装指南](docs/linux-gui.md#安装) |
| 有源码，想自己构建 | [从源码构建并安装](docs/guide.md#install-source) |
| 已经在用旧版 | [从旧版更新](docs/guide.md#update) |
| 屏幕上出现了需要处理的提示 | [Linux 桌面指南](docs/linux-gui.md) · [命令行指南](docs/linux.md) | 安装、挂载、复用 SSH 设置、离线操作与文本合并 |
| [按提示排错](docs/troubleshooting.md) |

## 主要功能

- 支持 WebDAV、FTP / FTPS 和 SFTP。SFTP 可以直接使用本机 `~/.ssh/config` 里的别名、密钥、跳板机和已有的 SSH 主连接。
- 对文件或文件夹选「下载到这台 Mac，断网也能用」后，内容下载到这台 Mac 并长期保留。断网时可以打开、编辑、新建、重命名和删除，修改先保存在这台 Mac 上，联网后自动上传。
- 这台 Mac 和服务器同时改了同一个文件时，两个版本都会保留。服务器上的版本留在原路径，这台 Mac 上的修改另存为同一个文件夹里的 `文件名 (Harborleaf 冲突 …)` 副本，由你选择留哪个。如果在「设置」中打开「两个版本内容完全一样时，自动处理」，Harborleaf 会先在这台 Mac 的废纸篓中保留一份相同副本，再从文件夹和服务器上移除多余的副本。这项设置默认关闭。
- Finder 右键菜单提供「下载到这台 Mac，断网也能用」「不再保留在这台 Mac」「腾出这台 Mac 的空间」「立即同步」和「永久删除…」，文件旁的图标表示它是否已下载、是否已上传。
- 删除一律是永久删除，Harborleaf 不提供回收站。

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
| [按提示排错](docs/troubleshooting.md) | 按屏幕上的话查找原因、文件在哪里、下一步点什么 |
| [更新日志](CHANGELOG.md) | 各版本的变化、验收环境和已知限制 |
| 本文件 | 版本状态和入口 |
| [技术索引](https://github.com/Sigurd-git/Harborleaf/blob/main/docs/technical-index.md) | 实现概览、协议与服务契约、历版验收记录、开发者测试命令 |
| [第三方许可证清单](https://github.com/Sigurd-git/Harborleaf/blob/main/docs/third-party-licenses.md) | 许可证文本同时随应用安装在 `Harborleaf.app/Contents/Resources/ThirdPartyLicenses` |

## 参与开发与许可证

[开发与贡献指南](https://github.com/Sigurd-git/Harborleaf/blob/main/CONTRIBUTING.md)包含目录结构和双平台测试命令。[安全报告说明](https://github.com/Sigurd-git/Harborleaf/blob/main/SECURITY.md)提供私下报告方式。Harborleaf 自有代码采用 [MIT 许可证](LICENSE)。第三方代码遵循各自附带的许可证。

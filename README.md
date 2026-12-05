# Harborleaf

[English](README.en.md)

*Mount WebDAV, FTP / FTPS and SFTP folders in Finder. Files you keep on your Mac stay usable offline and upload when you reconnect.*

Harborleaf 让 WebDAV、FTP / FTPS 和 SFTP 服务器上的文件夹出现在 Finder 里。设为“断网也能用”并且已经完整下载到这台 Mac 的文件，断网时仍能打开和保存，恢复联网后自动上传到服务器。没有完整下载的文件断网时打不开。连到的服务器地址和上次不一样时，同步会暂停：已下载的文件仍可打开，在恢复同步之前不能保存到原位置。

<p align="center">
  <img src="https://github.com/Sigurd-git/Harborleaf/raw/main/docs/media/hero.png" alt="Harborleaf 复用本机 SSH 配置连接 SFTP，并用 AI 起草冲突文件的合并结果">
</p>

<p align="center">
  <a href="https://github.com/Sigurd-git/Harborleaf/releases/tag/v0.2.22"><b>下载 0.2.22</b></a> ·
  <a href="docs/guide.md">使用指南</a> ·
  <a href="docs/linux-gui.md">Linux 版</a> ·
  <a href="https://github.com/Sigurd-git/Harborleaf/blob/main/docs/media/harborleaf-demo.mp4">看 42 秒演示视频</a>
</p>

macOS 提供 Swift 桌面应用和 Finder 扩展。Linux 提供 GTK 桌面应用和命令行客户端，支持复用本机 SSH 配置和 AI 文本冲突合并。两个平台使用同一个 Go 离线引擎和 NFSv3。见 [Linux 桌面指南](docs/linux-gui.md) 和 [Linux 命令行指南](docs/linux.md)。

## 演示

[![演示动图：用 SSH 配置里的 lab-server 别名连接 SFTP，再用 Claude 起草文件合并结果，预览后确认保存](https://github.com/Sigurd-git/Harborleaf/raw/main/docs/media/harborleaf-demo.gif)](https://github.com/Sigurd-git/Harborleaf/blob/main/docs/media/harborleaf-demo.mp4)

[完整视频（MP4，42 秒）](https://github.com/Sigurd-git/Harborleaf/blob/main/docs/media/harborleaf-demo.mp4)演示如何用本机 `~/.ssh/config` 连接 SFTP，在 Finder 里离线编辑和同步，以及如何让 AI 起草合并结果并在保存前核对。

<b>复用本机的 SSH 配置。</b>新建 SFTP 连接时选择「这台 Mac 已有的 SSH 设置」，填终端里已经能连通的 SSH 别名。Harborleaf 沿用账号、密钥、跳板机和已有的 SSH 主连接。

<b>用 AI 合并两边的修改。</b>Harborleaf 保留服务器版和本机版。开启「AI 冲突建议」后（默认关闭），可用你已登录的 Claude 或 ChatGPT 起草合并结果。先预览并核对两边的修改，再确认是否将合并结果保存为服务器版。本机版仍作为副本保留。

<img src="https://github.com/Sigurd-git/Harborleaf/raw/main/docs/media/conflict.png" alt="冲突处理面板列出服务器版和本机版，旁边是 Claude 起草的合并结果预览">

<b>在 Finder 里操作。</b>右键文件或文件夹，选「下载到这台 Mac，断网也能用」。文件旁的小图标告诉你它是否已下载、是否已上传。

<img src="https://github.com/Sigurd-git/Harborleaf/raw/main/docs/media/finder.png" alt="右键选中的 previews 文件夹，菜单高亮离线下载命令，右侧说明四种状态图标">

<b>断网照常用。</b>已下载的文件可以打开、编辑和保存，修改先存在这台 Mac 上，恢复联网后自动上传。

<img src="https://github.com/Sigurd-git/Harborleaf/raw/main/docs/media/offline.png" alt="断网时，已保存的 methods.md 旁显示蓝色等待上传图标，服务器副本暂时仍是旧内容">

## 当前版本

| 项目 | 状态 |
| --- | --- |
| 版本 | [0.2.22（build 28）预发布](https://github.com/Sigurd-git/Harborleaf/releases/tag/v0.2.22) |
| 架构 | macOS 的发布目标为 Apple Silicon（arm64）。Linux 桌面版和命令行在 x86_64 上构建和测试 |
| 系统 | 二进制的部署目标为 macOS 14.0。GitHub Actions 使用 Apple Silicon macOS 15 验证候选安装包 |
| 获取方式 | [GitHub Releases · 全部版本](https://github.com/Sigurd-git/Harborleaf/releases) 提供 macOS 安装包、Linux 桌面版和命令行压缩包及 SHA-256 校验文件 |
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
| 屏幕上出现了需要处理的提示 | [按提示排错](docs/troubleshooting.md) |

## 主要功能

- 支持 WebDAV、FTP / FTPS 和 SFTP。SFTP 可以直接使用本机 `~/.ssh/config` 里的别名、密钥、跳板机和已有的 SSH 主连接。
- 对文件或文件夹选「下载到这台 Mac，断网也能用」后，内容下载到这台 Mac 并长期保留。断网时可以打开、编辑、新建、重命名和删除，修改先保存在这台 Mac 上，联网后自动上传。
- 这台 Mac 和服务器同时改了同一个文件时，两个版本都会保留。服务器上的版本留在原路径，这台 Mac 上的修改另存为同一个文件夹里的 `文件名 (Harborleaf 冲突 …)` 副本，由你选择留哪个。可以在「设置」里打开「两个版本内容完全一样时，自动处理」（默认关闭）：打开后，完全相同的多余副本会在这台 Mac 的废纸篓里留一份，再从文件夹和服务器上删除。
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

安装包的 `Documentation` 文件夹带有下表前四份文档。其余材料保存在 GitHub 仓库，需要仓库访问权限。

| 文档 | 内容 |
| --- | --- |
| [使用指南](docs/guide.md) | 安装、连接、断网使用、更新、数据位置和备份 |
| [按提示排错](docs/troubleshooting.md) | 按屏幕上的话查找原因、文件在哪里、下一步点什么 |
| [更新日志](CHANGELOG.md) | 各版本的变化、验收环境和已知限制 |
| 本文件 | 版本状态和入口 |
| [技术索引](https://github.com/Sigurd-git/Harborleaf/blob/main/docs/technical-index.md) | 实现概览、协议与服务契约、历版验收记录、开发者测试命令 |
| [第三方许可证清单](https://github.com/Sigurd-git/Harborleaf/blob/main/docs/third-party-licenses.md) | 许可证文本同时随应用安装在 `Harborleaf.app/Contents/Resources/ThirdPartyLicenses` |

## 参与开发与许可证

[开发与贡献指南](https://github.com/Sigurd-git/Harborleaf/blob/main/CONTRIBUTING.md)包含目录结构和双平台测试命令。[安全报告说明](https://github.com/Sigurd-git/Harborleaf/blob/main/SECURITY.md)提供私下报告方式。Harborleaf 自有代码采用 [MIT 许可证](LICENSE)。第三方代码遵循各自附带的许可证。

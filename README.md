# CloudMount

CloudMount 把 WebDAV、FTP / FTPS 和 SFTP 服务器挂载成 Finder 里的文件夹。设为离线可用并且已经完整下载到本机的文件，断网时仍能打开和保存，恢复联网后自动同步回服务器。没有完整下载的文件断网时打不开。SSH 目标发生变化时，已下载的文件仍可打开，在恢复连接之前不能保存到原位置。

它是原生 macOS 应用，文件访问使用系统自带的 NFS，无需安装 macFUSE。

## 当前版本

| 项目 | 状态 |
| --- | --- |
| 版本 | 0.2.16（build 22），GitHub 预发布 |
| 架构 | Apple Silicon（arm64）。Intel 尚未验证 |
| 系统 | 二进制的部署目标为 macOS 14.0。候选版本于 2026 年 11 月 19 日在 macOS 27.0.1 上实测，macOS 14 至 26 待实机验收 |
| 获取方式 | [GitHub 预发布](https://github.com/Sigurd-git/cloudmount/releases/tag/v0.2.16)提供本机试用 DMG、ZIP 和 SHA‑256 校验文件。也可以从源码构建 |
| 签名 | 本机构建和试用包使用 ad hoc 签名，未经 Apple 公证 |

每个版本改了什么、在什么环境验收过，见 [更新日志](CHANGELOG.md)。

## 从哪里开始

第一次使用请读 [使用指南](docs/guide.md)。它按安装、挂载、确认离线内容就绪、暂停同步后编辑、继续同步后核对服务器的顺序走完全程。

| 你的情况 | 入口 |
| --- | --- |
| 拿到了 DMG 或 ZIP 安装包 | [从安装包安装](docs/guide.md#install-package) |
| 有源码，想自己构建 | [从源码构建并安装](docs/guide.md#install-source) |
| 已经在用旧版 | [从旧版更新](docs/guide.md#update) |
| 屏幕上出现了需要处理的提示 | [按提示排错](docs/troubleshooting.md) |

## 主要功能

- 支持 WebDAV、FTP / FTPS 和 SFTP。SFTP 可以直接使用本机 `~/.ssh/config` 里的别名、密钥、跳板机和已有的 SSH 主连接。
- 把文件或文件夹设为「使离线可用」后，内容下载到本机并长期保留。断网时可以打开、编辑、新建、重命名和删除，修改先保存在本机，联网后自动同步。
- 本地和服务器同时改了同一个文件时，两个版本都会保留。服务器版本留在原路径，本机修改另存为同目录下的 `文件名 (CloudMount 冲突 …)` 副本。
- Finder 右键菜单提供「使离线可用」「仅在线」「释放本地空间」「立即同步」和「永久删除…」，文件旁显示离线和同步状态图标。
- 可选的 Sheru 文件管理器集成，详见指南的 [Sheru 一节](docs/guide.md#sheru)。
- 删除一律是永久删除，CloudMount 不提供回收站。

## 从源码构建

需要 Xcode 与 Swift 6、Go（CGO 与 SQLite，工具链版本固定在 `release.json`）和 [uv](https://docs.astral.sh/uv/)。应用本身不依赖 Python，Python 只用于构建清单和测试脚本。

```sh
uv sync --locked
bash scripts/build-app.sh
```

构建结果是 `dist/CloudMount.app` 和 `dist/build-manifest.json`。设置 `CLOUDMOUNT_OUTPUT_DIR` 可以换一个输出目录。安装步骤见 [使用指南](docs/guide.md#install-source)。

制作 DMG 和 ZIP、签名、公证和发布验收属于维护者流程，见 [发布操作](https://github.com/Sigurd-git/cloudmount/blob/main/docs/release.md)。

## 文档

安装包的 `Documentation` 文件夹带有下表前四份文档。其余材料保存在 GitHub 仓库，需要仓库访问权限。

| 文档 | 内容 |
| --- | --- |
| [使用指南](docs/guide.md) | 安装、挂载、离线使用、更新、数据位置和备份 |
| [按提示排错](docs/troubleshooting.md) | 按屏幕上的话查找原因、文件在哪里、下一步点什么 |
| [更新日志](CHANGELOG.md) | 各版本的变化、验收环境和已知限制 |
| 本文件 | 版本状态和入口 |
| [技术索引](https://github.com/Sigurd-git/cloudmount/blob/main/docs/technical-index.md) | 实现概览、协议与服务契约、历版验收记录、开发者测试命令 |
| [Sheru 集成说明](https://github.com/Sigurd-git/cloudmount/blob/main/integrations/sheru/README.md) | 连接器与原生桥接的构建、安装和回退 |
| [第三方许可证清单](https://github.com/Sigurd-git/cloudmount/blob/main/docs/third-party-licenses.md) | 许可证文本同时随应用安装在 `CloudMount.app/Contents/Resources/ThirdPartyLicenses` |

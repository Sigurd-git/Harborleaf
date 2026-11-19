# CloudMount 发布操作

`release.json` 是 App 和 Finder 扩展的版本来源。普通构建和打包使用 `dist/`。指定绝对路径的 `CLOUDMOUNT_OUTPUT_DIR` 可在独立目录交付 App、构建清单、DMG、ZIP 和校验文件。选项目的忽略目录或项目外的路径。构建使用 Swift 6、Xcode 和 `release.json` 中固定的 Go 工具链。用 `uv sync --locked` 准备 Python 脚本。

## 本地候选包

```sh
export CLOUDMOUNT_OUTPUT_DIR="$PWD/.test-work/release-candidate"
bash scripts/build-app.sh
bash scripts/package-release.sh
(cd "$CLOUDMOUNT_OUTPUT_DIR" && shasum -a 256 -c SHA256SUMS.txt)
```

候选包文件名有 `-local` 后缀。普通构建使用 ad hoc 签名。构建清单记录 HEAD、指向 HEAD 的标签、工作区是否干净、源码摘要、工具链和各可执行文件 SHA-256、架构及 Mach-O 部署目标。打包会重新核对源码与成品，打开两种成品并逐一核对签名、二进制、安装指南、链接和许可说明。

在 GitHub 提供试用包时，标记为预发布，注明 ad hoc 签名和未经 Apple 公证。从 Release 草稿重新下载 DMG、ZIP 和 SHA256SUMS.txt，校验通过后再发布。

独立 rclone 由固定的仓库内 v1.75.2 源码构建。CloudMount 的历史连接使用 rclone `serve nfs`。本构建未启用依赖 macFUSE 头文件的 `cmount`。`Engine/bin` 及 `Vendor/rclone/<架构>/rclone` 是既有开发测试路径，可继续手动构建引擎或使用 `scripts/fetch-engine.sh` 取官方归档。验收正式包时直接使用待测 App 内的二进制和许可证。

`release.json` 的最低系统字段是构建门槛。公开说明的系统和架构应以实际下载安装验收为准。GitHub Actions 当前用 Apple Silicon macOS 15 跑候选包和回归测试。macOS 14 的实机验收单独记录。

## 提交后的正式包

在干净的 Apple Silicon 检出上使用与版本完全一致的 `v<版本>` 标签。正式包需要有效的 Developer ID Application 私钥身份、授权现有 App Group 的主程序与 Finder 扩展各自的 provisioning profile，以及预先在本机 Keychain 配置的公证账户。设置以下变量后再运行正式命令。

| 变量 | 值 |
| --- | --- |
| `CLOUDMOUNT_SIGN_IDENTITY` | Developer ID Application 证书名或其本机指纹 |
| `CLOUDMOUNT_APP_PROVISIONING_PROFILE` | 主程序 .provisionprofile 路径 |
| `CLOUDMOUNT_FINDER_PROVISIONING_PROFILE` | Finder 扩展 .provisionprofile 路径 |
| `CLOUDMOUNT_NOTARY_PROFILE` | 本机 Keychain 保存的公证配置名 |

```sh
export CLOUDMOUNT_OUTPUT_DIR="$PWD/.test-work/release-distribution"
bash scripts/build-app.sh
bash scripts/package-release.sh --notarize
(cd "$CLOUDMOUNT_OUTPUT_DIR" && shasum -a 256 -c SHA256SUMS.txt)
```

`--notarize` 会把 App 的暂存 ZIP 和签名 DMG 发送给 Apple，等待接受并附加公证票据。ZIP 中的 App 带自身票据。脚本核对 Developer ID 团队、时间戳、hardened runtime、provisioning profile 和 Gatekeeper 结果。为正式成品保留每次公证的提交 ID。App Group 决定 Finder 扩展能否与应用共享状态，须在干净的账户上验证实际菜单动作。[Apple 分发签名](https://developer.apple.com/documentation/xcode/creating-distribution-signed-code-for-the-mac) · [Apple 公证说明](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)

GitHub Actions 生成候选包。正式 Release 草稿上传签名包及 `SHA256SUMS.txt` 后，从草稿重新下载并核对哈希。保留下载隔离标记，在声明的最低系统上安装。记录安装、首次挂载、Finder 右键、离线内容就绪及暂停和继续同步后的字节核对。验证期间保持宿主 Mac 联网。Sheru 使用适配版本另验应用内预览和打开。

回退测试使用独立连接。在旧版停止服务后，备份应用、连接配置、数据库、WAL、缓存、冲突副本与待写回队列。记录文件哈希、固定规则和操作 ID，升级后恢复备份，再逐项复核。迁移和回退应都使用测试连接，正式连接的数据保留位置可查阅迁移说明。[迁移与数据备份](migration-0.2.md)

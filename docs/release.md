# Harborleaf 发布操作

`release.json` 是 App 和 Finder 扩展的版本来源。普通构建和打包使用 `dist/`。指定绝对路径的 `HARBORLEAF_OUTPUT_DIR` 可在独立目录交付 App、构建清单、DMG、ZIP 和校验文件。选项目的忽略目录或项目外的路径。构建使用 Swift 6、Xcode 和 `release.json` 中固定的 Go 工具链。用 `uv sync --locked` 准备 Python 脚本。

## 开发版 · macOS arm64

推送 `dev` 后，GitHub Actions 构建并检查 macOS 开发包。通过后发布为 `dev-<构建号>-<提交 SHA 前 12 位>` 公开预发布，校验公开下载的 DMG 后再将签名的 `appcast.xml` 推送到 `dev-updates` 分支。开发包使用 Actions 运行编号作为构建号，同一次运行重试时沿用原编号。[开发版更新源](https://raw.githubusercontent.com/Sigurd-git/Harborleaf/dev-updates/appcast.xml)

首次启用时，在仓库的 **Settings → Environments** 配置 `harborleaf-dev-release`，选择仅允许 `dev` 分支部署，并在该环境保存 `HARBORLEAF_DEV_SIGNING_KEY`。首次生成时，在自己的 Mac 用 OpenSSL 3 创建专用 Ed25519 PEM，将私钥保存在仓库外并备份至受保护的存储。已有该 Secret 时跳过下方写入步骤，后续发布继续使用同一把密钥。

```sh
umask 077
mkdir -p "$HOME/.config/harborleaf"
harborleaf_dev_key="$HOME/.config/harborleaf/dev-signing-key.pem"
test -f "$harborleaf_dev_key" || openssl genpkey -algorithm ED25519 -out "$harborleaf_dev_key"
gh secret set HARBORLEAF_DEV_SIGNING_KEY --env harborleaf-dev-release \
  --repo Sigurd-git/Harborleaf < "$harborleaf_dev_key"
```

为已有频道补配时，使用原私钥备份，并核对其公钥与 `dev-updates/public-key.txt` 匹配。已安装的开发包信任首次发布的公钥。

配置后推送 `dev` 或重新运行最近一次失败的开发构建。首次从预发布页下载并安装明确标为 **Development build** 的 DMG。下一次开发发布后，在 Mac 上确认「检查更新 → 安装并重新打开」会升级至新的开发构建。正式包继续使用下文的稳定发布流程。

## 三平台 GitHub Release

`v<版本>` Release 同时交付 macOS arm64、Linux x86_64 和 Windows x64（x86-64）。推送与 `release.json` 一致的标签后，等待该标签的 GitHub Actions 检查通过。macOS 作业校验 DMG 和 ZIP，并演练上传故障恢复。Linux 作业验证实际挂载、离线编辑、GTK 界面和卸载。Windows 作业校验 x64 ZIP，在 Windows 上安装 WinFsp，并验证回环 WebDAV 盘符的离线读写与上传。

从同一次标签运行下载 `harborleaf-candidate-arm64`、`harborleaf-linux-x86_64` 和 `harborleaf-windows-x86_64`。先使用 macOS 和 Windows 产物中的 `SHA256SUMS.txt` 分别校验，再把安装包放在同一目录，运行以下命令生成统一校验文件。

```sh
shasum -a 256 Harborleaf-*.dmg Harborleaf-*.zip Harborleaf-*-linux-x86_64.tar.gz > SHA256SUMS.txt
shasum -a 256 -c SHA256SUMS.txt
```

把四份安装包及统一校验文件上传到同一 Release 草稿，再下载到空目录重新校验。发布说明列出架构、系统要求、签名状态、安装及旧数据迁移入口。Windows ZIP 需要 WinFsp 和 WebView2 Runtime，当前 Windows 候选包未做 Authenticode 签名。使用 macOS ad hoc 包时选择 GitHub 的 **Pre-release**。制作正式版时，使用下文经过 Developer ID 签名并公证的 macOS 包与同标签的 Linux 和 Windows 包，重新生成统一校验文件。

也可以让 GitHub 直接把标签构建的附件放入预发布草稿。先创建与标签同名的预发布草稿，再从默认分支运行 Actions 中的 **Attach tested packages to a prerelease draft**，输入三平台标签运行的 ID。该操作会校验标签和构建清单，并上传四个安装包、构建清单和统一校验文件。维护者下载复核后，在草稿中点击发布。

## 本地候选包

```sh
export HARBORLEAF_OUTPUT_DIR="$PWD/.test-work/release-candidate"
bash scripts/build-app.sh
bash scripts/package-release.sh
(cd "$HARBORLEAF_OUTPUT_DIR" && shasum -a 256 -c SHA256SUMS.txt)
```

候选包文件名有 `-local` 后缀。普通构建使用 ad hoc 签名。构建清单记录 HEAD、指向 HEAD 的标签、工作区是否干净、源码摘要、工具链和各可执行文件 SHA-256、架构及 Mach-O 部署目标。打包会重新核对源码与成品，打开两种成品并逐一核对签名、二进制、安装指南、链接和许可说明。

ad hoc 签名没有 provisioning profile 为 App Group 授权，macOS 会把共享容器当作其他应用的数据并向用户请求访问。这类构建因此把主程序和 Finder 扩展 Info.plist 的 `HarborleafFinderIntegrationAuthorized` 写为 `false`，两者的签名都不声明 App Group，应用和扩展据此停用依赖共享容器的 Finder 集成。构建清单的 `finder_integration_authorized` 记录该值。开发版同样使用 ad hoc 签名，结果相同。

在 GitHub 提供试用包时，标记为预发布，注明 ad hoc 签名和未经 Apple 公证。从 Release 草稿重新下载 DMG、ZIP 和 SHA256SUMS.txt，校验通过后再发布。

独立 rclone 由固定的仓库内 v1.75.2 源码构建。Harborleaf 的历史连接使用 rclone `serve nfs`。本构建未启用依赖 macFUSE 头文件的 `cmount`。`Engine/bin` 及 `Vendor/rclone/<架构>/rclone` 是既有开发测试路径，可继续手动构建引擎或使用 `scripts/fetch-engine.sh` 取官方归档。验收正式包时直接使用待测 App 内的二进制和许可证。

`release.json` 的最低系统字段是构建门槛。公开说明的系统和架构应以实际下载安装验收为准。GitHub Actions 当前用 Apple Silicon macOS 15 跑候选包和回归测试。macOS 14 的实机验收单独记录。

## 提交后的正式包

在干净的 Apple Silicon 检出上使用与版本完全一致的 `v<版本>` 标签。正式包需要有效的 Developer ID Application 私钥身份、授权现有 App Group 的主程序与 Finder 扩展各自的 provisioning profile，以及预先在本机 Keychain 配置的公证账户。设置以下变量后再运行正式命令。

| 变量 | 值 |
| --- | --- |
| `HARBORLEAF_SIGN_IDENTITY` | Developer ID Application 证书名或其本机指纹 |
| `HARBORLEAF_APP_PROVISIONING_PROFILE` | 主程序 .provisionprofile 路径 |
| `HARBORLEAF_FINDER_PROVISIONING_PROFILE` | Finder 扩展 .provisionprofile 路径 |
| `HARBORLEAF_NOTARY_PROFILE` | 本机 Keychain 保存的公证配置名 |

### 首次准备签名材料

以下材料只保存在维护者的 Mac 和 Apple Developer 账户中。私钥、`.p12`、API 密钥和专用密码不要提交到仓库，也不要发到聊天或议题里。

1. 在 [Apple Developer 账户](https://developer.apple.com/account) 的会员信息中记下 10 位 Team ID。
2. 由账户持有人（Account Holder）在 Certificates 页面创建 Developer ID Application 证书，安装到登录钥匙串。`security find-identity -v -p codesigning` 列出的名称即 `HARBORLEAF_SIGN_IDENTITY`。
3. 在 Identifiers 页面注册 App Group `group.com.sigurd.harborleaf`，再注册 App ID `com.sigurd.harborleaf` 和 `com.sigurd.harborleaf.finder`，两者都启用 App Groups 并选中该组。
4. 在 Profiles 页面为两个 App ID 各创建一个 Developer ID 类型的 macOS provisioning profile，下载到仓库以外的目录。
5. 在 App Store Connect 的 Users and Access › Integrations 创建 API 密钥（也可用 Apple ID 加 App 专用密码），然后在终端按提示保存一次：

```sh
xcrun notarytool store-credentials harborleaf-notary \
  --key /path/to/AuthKey_XXXXXXXXXX.p8 --key-id XXXXXXXXXX --issuer <Issuer ID>
```

Developer ID 构建会从 provisioning profile 读出 Team ID，为主程序和 Finder 扩展写入 `com.apple.application-identifier` 与 `com.apple.developer.team-identifier`。缺少这两项时，系统可能在启动时拒绝 `group.` 前缀的 App Group，即使签名和公证均已通过。

只有这条流程把两份 Info.plist 的 `HarborleafFinderIntegrationAuthorized` 写为 `true`。生成构建清单前，脚本核对主程序和扩展使用同一 Developer ID 团队、各自的 profile 授权该 App Group 且未过期、签名中的受限权限都在 profile 授权范围内；任一项不符时构建失败，不产出可安装的 App。正式打包要求清单中的 `finder_integration_authorized` 为 `true`。

### 构建与公证

`--preflight` 在本机完成全部正式包检查，包括干净的标签提交、签名、权限与 profile 一致、profile 未过期和 `syspolicy_check notary-submission`，不向 Apple 发送任何内容，也不需要公证配置。

```sh
export HARBORLEAF_OUTPUT_DIR="$PWD/.test-work/release-distribution"
bash scripts/build-app.sh
bash scripts/package-release.sh --preflight
bash scripts/package-release.sh --notarize
(cd "$HARBORLEAF_OUTPUT_DIR" && shasum -a 256 -c SHA256SUMS.txt)
```

`--notarize` 会把 App 的暂存 ZIP 和签名 DMG 发送给 Apple，等待接受并附加公证票据。ZIP 中的 App 带自身票据。脚本核对 Developer ID 团队、时间戳、hardened runtime、provisioning profile 和 Gatekeeper 结果。为正式成品保留每次公证的提交 ID。App Group 决定 Finder 扩展能否与应用共享状态，须在干净的账户上验证实际菜单动作。[Apple 分发签名](https://developer.apple.com/documentation/xcode/creating-distribution-signed-code-for-the-mac) · [Apple 公证说明](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)

GitHub Actions 生成候选包。正式 Release 草稿上传签名包及 `SHA256SUMS.txt` 后，从草稿重新下载并核对哈希。保留下载隔离标记，在声明的最低系统上安装。记录安装、首次挂载、Finder 右键、离线内容就绪及暂停和继续同步后的字节核对。验证期间保持宿主 Mac 联网。

回退测试使用独立连接。在旧版停止服务后，备份应用、连接配置、数据库、WAL、缓存、冲突副本与待写回队列。记录文件哈希、固定规则和操作 ID，升级后恢复备份，再逐项复核。迁移和回退应都使用测试连接，正式连接的数据保留位置可查阅迁移说明。[迁移与数据备份](migration-0.2.md)

## 发布应用内更新

macOS 发行包使用 Sparkle。构建脚本从 Sparkle 官方发布页获取固定版本并核对 SHA-256。应用写入渠道的 Sparkle Ed25519 公钥后才显示「检查更新…」。Sparkle 用这个公钥验证更新源和更新包，在解包前验签。它比较应用内的构建号，频道内每次发布都需递增。正式和旧预览渠道从 `release.json` 读取版本号与构建号。

| 包 | Sparkle 钥匙串账户 | 仓库中的更新源 |
| --- | --- | --- |
| Developer ID 签名且已公证的正式包 | `harborleaf-updates` | `updates/macos-updates/appcast.xml` |
| ad hoc 签名的公开试用包 | `harborleaf-preview-updates` | `updates/macos-preview-updates/appcast.xml` |

### GitHub 预发布

预发布渠道使用 `release.json` 中的 `preview_update_public_key`。在保存原 Ed25519 PEM 私钥的维护机器上配置一次 GitHub Actions secret。请为路径指定私钥文件，私钥继续保存在仓库外。

```sh
gh secret set HARBORLEAF_PREVIEW_SIGNING_KEY --repo Sigurd-git/Harborleaf < /path/to/existing-preview-key.pem
```

通过 GitHub 发布已验收的预发布后，**Publish the signed macOS preview feed** 会自动将公开下载的 DMG 和构建清单与该标签的 CI 产物逐字节比对。它使用同一把密钥签署 DMG 和更新源，再将新更新源提交到默认分支。旧版 Harborleaf 根据已有公钥验证签名，再显示更新。保留原密钥并递增 `release.json` 的构建号。

首次配置、回填已有 Release 或重试时，从默认分支手动运行同一工作流。选择希望用户通过应用内更新收到的已公开预发布版本。重跑会保留已经发布的更新版本或更高构建号。

```sh
gh workflow run update-preview-feed.yml --ref main -f tag=v0.2.22
```

每次发布后可以在 Actions 查看同步状态。流程需要能下载标签构建的产物，以及默认分支允许工作流提交签名的更新源。若使用 GitHub Actions 自带令牌发布 Release，请随后显式触发这个工作流。GitHub 对这个令牌引起的发布事件不会再启动其他工作流。

### 在维护者的 Mac 上发布签名 ZIP

构建时可通过 `HARBORLEAF_UPDATE_PUBLIC_KEY` 设置该渠道的公钥，并通过 `HARBORLEAF_UPDATE_KEY_ACCOUNT` 指定对应的 Sparkle 钥匙串账户。首次准备时保存私钥备份，后续版本继续使用同一把密钥。下面以正式渠道为例。

```sh
bash scripts/fetch-sparkle.sh "$PWD/.test-work/sparkle"
export HARBORLEAF_UPDATE_KEY_ACCOUNT=harborleaf-updates
.test-work/sparkle/bin/generate_keys --account "$HARBORLEAF_UPDATE_KEY_ACCOUNT"
export HARBORLEAF_UPDATE_PUBLIC_KEY="$(.test-work/sparkle/bin/generate_keys --account "$HARBORLEAF_UPDATE_KEY_ACCOUNT" -p)"
```

按对应渠道构建和打包。正式包使用 `--notarize`，试用包用普通打包命令。脚本会在输出目录的 `<包名>-updates/` 下生成仅含 App 的 `*-update.zip` 和签名的 `appcast.xml`。如果通过这条路径发布到已有渠道，使用与已安装版本的公钥对应的私钥。

1. 把 `*-update.zip` 与手动安装包一起上传到版本的 GitHub Release（`v<版本>`），发布后确认 ZIP 的下载地址可用。
2. 将签名的 `appcast.xml` 提交到默认分支中对应渠道的固定路径。
3. 用同一渠道、已启用自动更新的较早构建验证「检查更新 → 安装并重新打开」。确认已挂载的测试连接能安全断开、正在使用的卷会阻止退出、重启后的版本和 Finder 扩展正确。当前已发布的 0.2.19 用户需先手动安装一次带应用内更新的版本。

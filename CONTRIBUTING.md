# 开发与贡献

从源码仓库根目录执行下列命令。Go 工具链固定在 release.json 和 Engine/go.mod。Swift 应用需要 macOS、Xcode 和 Swift 6。Linux 客户端依赖 Go、CGO 和 C 编译器。协议测试依赖 Python 3.11 或更高版本、uv 和 OpenSSH 客户端。

## 代码结构

- `Sources/Harborleaf`、`Sources/HarborleafCore` 和 `Sources/HarborleafFinder` 分别实现 macOS 界面、连接生命周期和 Finder 集成。
- `Engine/cmd/harborleaf-service` 接受 macOS 的私有配置管道，也提供 Linux 配置及控制命令。
- `Engine/cmd/harborleaf-windows` 提供 Windows x64 桌面界面和 WinFsp 盘符入口，使用相同的离线引擎。
- `Engine/internal/remote` 实现各协议，`store` 管理 SQLite 缓存和待同步操作，`nfsserver` 提供回环 NFSv3。
- `Engine/third_party/rclone` 是锁定的上游源码及本项目使用的补丁。依赖版本或补丁变化应同时核对许可清单和分发产物。
- `scripts/protocol-fixture.py` 为测试创建独立的本地协议服务器。输出文件请放在已忽略的 `.test-work/`。

## 运行验证

```sh
uv sync --locked
uv run --locked python -m unittest discover -s Tests/OfflineFaultTooling -v
uv run --locked python scripts/test-latency-proxy.py
(cd Engine && HARBORLEAF_REAL_FIXTURE=1 ssh-agent go test -p 1 -count=1 -mod=readonly ./...)
```

临时 SSH agent 随测试命令退出，无需加载个人密钥。在 Linux 上，运行 `bash scripts/build-linux.sh`。在装有 NFS 客户端且有挂载权限的 Linux 主机上，运行 `bash scripts/test-linux-mount.sh` 验证读写和卸载。

在 Linux 上也可以运行 `HARBORLEAF_WINDOWS_TESTS=1 bash scripts/build-windows.sh` 交叉构建 Windows x64 ZIP 和测试程序。在安装了 WinFsp 2.1 的 Windows 主机上，设置 `$env:HARBORLEAF_TEST_WINFSP = '1'`，再运行 `Harborleaf-windows-x86_64.test.exe -test.v`。用例会挂载临时 WebDAV 服务器，验证离线重启、读取、保存、恢复同步和断开。[Windows 构建依赖](docs/windows.md#设置与构建)

在 Mac 上另行运行：

```sh
swift test
bash scripts/build-app.sh
bash scripts/package-release.sh
```

CI 定义在 [.github/workflows/harborleaf.yml](.github/workflows/harborleaf.yml)。[技术索引](docs/technical-index.md)说明缓存、挂载和离线故障验收。

## 更新 README 截图和演示视频

仓库首页 `README.md` 使用英语，`README.en.md` 保留同一份英文内容以兼容旧链接，`README.zh-CN.md` 提供对应的中文内容。更改说明时同步两种语言。英文配图、动图、4K 影片和字幕位于 `docs/media/en/`，中文素材位于 `docs/media/`。

安装 uv、FFmpeg、Chrome 或 Chromium，以及 Noto Sans CJK SC 和 Noto Serif CJK SC 字体后，在仓库根目录运行 `bash scripts/make-demo.sh`。脚本从乐谱合成配乐，再按相同的分镜生成两套 42 秒影片、单语字幕与 README 图像。分镜与文案位于 `scripts/demo/timeline.js`，视觉样式位于 `scripts/demo/stage.css`。[配乐来源与 CC0 授权](scripts/demo/MUSIC.md)

两套影片和 README 配图都使用 `scripts/demo/native/` 中的 macOS 和 Finder 真实画面。更换应用画面时，在 Mac 上运行 `bash scripts/render-ui-previews.sh "$PWD/.test-work/ui/native"`，再选用该目录 `out` 中的对应截图。Finder 菜单使用独立测试连接，在 Finder 中打开示例文件夹后截取。现有原生画面采用简体中文，英文版的标题、说明和字幕使用英语。

要单独检查英文镜头，可运行以下命令。将 `--language en` 改为 `--language zh` 可查看同一时刻的中文画面。

```sh
uv run --no-project --with playwright --with Pillow python scripts/demo/capture.py \
  scripts/demo .test-work/ui/frames --language en --frames 6,15.5,20.4,35.9
```

## 发布新版本

每个新版本（含预发布）从同一 `v<版本>` 标签构建 macOS arm64、Linux x86_64 和 Windows x64 安装包。更新 `release.json` 和更新日志，等三端 CI 通过后，将 macOS 的 DMG 和 ZIP、Linux 的 tar.gz、Windows 的 ZIP 和统一的 `SHA256SUMS.txt` 附到同一草稿。重新下载并核对校验和后再发布。公开下载链接采用已发布的版本。

发布说明须标明架构、验证过的系统，以及各安装包的签名和公证状态。ad hoc macOS 包作为预发布版交付。[发布操作](docs/release.md)

## 提交改动

请在 issue 或 PR 中说明平台、版本、复现步骤、预期行为和已运行的测试。涉及持久化状态、协议或写入语义的变更请覆盖失败或重试路径。用临时目录和独立的回环测试服务器验证断线行为，保持宿主机网络连接。分享日志前移除个人目录、账户名、服务器地址、私钥、访问令牌及真实文件名。

项目自有代码采用 [MIT](LICENSE)。第三方代码、许可证、NOTICE 和应附的源代码按原条款分发，见 [第三方许可证清单](docs/third-party-licenses.md)。

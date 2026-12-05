# 开发与贡献

从源码仓库根目录执行下列命令。Go 工具链固定在 release.json 和 Engine/go.mod。Swift 应用需要 macOS、Xcode 和 Swift 6。Linux 客户端依赖 Go、CGO 和 C 编译器。协议测试依赖 Python 3.11 或更高版本、uv 和 OpenSSH 客户端。

## 代码结构

- `Sources/Harborleaf`、`Sources/HarborleafCore` 和 `Sources/HarborleafFinder` 分别实现 macOS 界面、连接生命周期和 Finder 集成。
- `Engine/cmd/harborleaf-service` 接受 macOS 的私有配置管道，也提供 Linux 配置及控制命令。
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

在 Mac 上另行运行：

```sh
swift test
bash scripts/build-app.sh
bash scripts/package-release.sh
```

CI 定义在 [.github/workflows/harborleaf.yml](.github/workflows/harborleaf.yml)。[技术索引](docs/technical-index.md)说明缓存、挂载和离线故障验收。

## 更新 README 截图和演示视频

运行 `bash scripts/make-demo.sh` 可重新生成 `docs/media/` 中的 4K 配图、42 秒 MP4 和 README 动图。需要 uv、ffmpeg 和 Chrome 或 Chromium。Linux 主机还需安装简体中文字体（例如 Noto Sans CJK SC）。片中的文案、分镜和取景位置在 `scripts/demo/`。

`scripts/demo/native/` 保存 macOS 上使用示例数据采集的原生窗口和 Finder 菜单。更新界面素材时，在 Mac 上用 `scripts/render-ui-previews.sh` 导出对应版本的 SwiftUI 视图，另行采集系统确认框及已启用扩展的 Finder 选区和菜单。保留原窗口比例，按新图核对 `timeline.js` 中以 macOS 点为单位的取景位置。

字幕及镜头时间在 `scripts/demo/timeline.js`。调整后可用 `uv run --no-project --with playwright python scripts/demo/capture.py scripts/demo .test-work/ui/frames --frames 6,15.5,31,38.3` 检查 SSH、Finder、合并预览和最终确认的单帧。

## 发布新版本

每个新版本（含预发布）都必须在同一个 GitHub Release 中提供 **macOS 和 Linux** 的可下载安装包。两端都从同一 `v<版本>` 标签构建。更新 `release.json`、更新日志和 README 的版本下载链接，等两端 CI 通过后，将 macOS Apple Silicon 的 DMG 和 ZIP、Linux x86_64 的 tar.gz 及覆盖三个文件的 `SHA256SUMS.txt` 附到草稿。重新下载并核对校验和后再发布。

发布说明须标明架构、验证过的系统以及 macOS 的签名和公证状态。ad hoc 构建须标为预发布。详见[发布操作](docs/release.md)。

## 提交改动

请在 issue 或 PR 中说明平台、版本、复现步骤、预期行为和已运行的测试。涉及持久化状态、协议或写入语义的变更请覆盖失败或重试路径。用临时目录和独立的回环测试服务器验证断线行为，保持宿主机网络连接。分享日志前移除个人目录、账户名、服务器地址、私钥、访问令牌及真实文件名。

项目自有代码采用 [MIT](LICENSE)。第三方代码、许可证、NOTICE 和应附的源代码按原条款分发，见 [第三方许可证清单](docs/third-party-licenses.md)。

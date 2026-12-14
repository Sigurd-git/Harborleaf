# Harborleaf 性能实测

以下是所标版本的历史数据。归档图库的测试结果保留供追溯，当前版本已移除该功能。

## 0.2.38 桌面交互与后台工作

以 `v0.2.37` 为基线，在同一台 Linux x86_64 主机使用 fast-anything 1.8.1 采样。回环 WebDAV、NFSv3 和 GTK 测试使用独立数据目录和合成文件。Windows 界面耗时在 Chromium 中测量应用实际内置的页面，驱动测试在原生 Windows 和 WinFsp 上运行。

fast-anything 采样显示，在轮询状态和分页列目录的混合负载中，`Store.Status` 占基线引擎累计 CPU 时间的 34.71%。换用当前文件夹查询后，`Store.DesktopStatus` 占这轮累计时间的 5.96%。GTK 的 `_show_files` 和 `_draw_transfers` 分别从 36.62% 和 8.64% 变为 2.94% 和 1.52%。对应改动包括复用 SQLite 目录快照、按当前视图缩小请求范围，并直接更新已有列表行。

| 实际操作 | 0.2.37 中位数 / P95 | 0.2.38 中位数 / P95 |
| --- | ---: | ---: |
| 12,288 个文件，读取完整连接状态 | 48.71 / 60.57 ms | 21.31 / 30.38 ms |
| 读取当前文件夹的状态，含 1,024 个文件 | 48.71 / 60.57 ms（原完整状态） | 4.73 / 7.91 ms |
| 读取连接摘要 | 48.71 / 60.57 ms（原完整状态） | 0.66 / 0.77 ms |
| GTK 刷新 4,096 项中一个状态图标 | 401.50 / 448.61 ms | 0.67 / 1.39 ms |
| GTK 刷新 100 项传输进度 | 87.58 / 136.79 ms | 1.17 / 8.03 ms |
| Windows 界面更新 500 项队列中的 25 项进度和磁盘用量 | 96.10 / 237.90 ms | 2.10 / 3.40 ms |
| 10,000 条归档记录，备份期间轮询未变化的图库 | 377.53 / 488.57 ms | 31.82 / 82.47 ms |
| 4,000 × 3,000 PNG 的实际 `reviewImages` 请求 | 665.18 / 856.28 ms | 258.59 / 444.48 ms |

连接状态每种取样 25 次，原响应为 783,075 字节。当前文件夹响应为 36,333 字节，连接摘要为 494 字节。Windows 界面连续更新 35 次，原页面替换了列表，更新后复用了同一个列表行、进度条和焦点。图库取样按往返顺序轮换执行，每种请求 15 次，覆盖同一个图库的总数、体积、搜索和备份提交后的列表更新。PNG 四轮交替运行共 32 次，原件哈希、差异像素、边界和生成的预览数据逐字节对应。

10,000 条记录下一次完整读取约 323 ms，关键词查询约 293 ms，GTK 与 WebView 均在后台读取。macOS 也将图库筛选移至后台，并减少无变化的 Finder 快照编码和会话恢复文件写入。交互延迟在 GTK 和 Chromium 中测量。NFS 宽目录分页和 16 MiB 文件读取用来检查文件系统行为与字节一致性，实际服务器吞吐量取决于缓存、协议和网络。

## 0.2.34 NFS 与 PNG 图像内核

基线为 `codex/webdav-attachment-archive` 的 `c6d0d50`。在 Linux x86_64、Intel Xeon Platinum 8573C、4 个 CPU 的容器配额下使用 Go 1.26.0、fast-anything 1.8.1 和私有回环 WebDAV 服务运行。测试通过 Harborleaf 服务的实际 NFSv3 TCP 接口和 HTTP 控制接口，使用独立数据目录和合成文件。

## 定位瓶颈

| 路径 | 实测结果 | CPU 采样 |
| --- | --- | --- |
| NFS 目录，4,097 项、70 次完整分页 | 热缓存中位数 60.23 ms，P95 102.90 ms | XDR 编码器累计占 20.58%，另有 Go GC、SQLite 和系统调用。fast-anything 对仓库内候选均未建议移植。 |
| NFS 连续读取 64 MiB | 冷读 486.62 ms，热读 320.76 ms，文件 SHA-256 核对一致 | 读取涉及 NFS、WebDAV、缓存和内核 I/O。采样未识别出可独立移植的计算热点。 |
| 4,000 × 3,000 PNG 图片冲突预览，9 次 | 插桩运行中位数 673.33 ms | fast-anything 统计 `raster.at` 和 `preview` 的累计比例分别为 34.46% 和 21.91%，两者调用有重叠。Go pprof 确认了取样和 8 位 alpha 运算的 CPU 开销。 |

`fast-anything scan` 通过 `go run ./cmd/harborleaf-service serve <profile>` 启动服务。用 NFS 客户端完成挂载协议、目录分页和字节读取。图片通过控制接口暂停同步、导入本地修改、更新回环服务器原件并恢复同步，生成真实冲突后请求 `reviewImages`。最后通过控制接口关停服务以写出 CPU 样本。

## Rust 改写及对照

Rust 处理常见 8 位 PNG 栅格的预览缩放、alpha 检测和差异掩码。解码和写出 PNG 由原有 Go 代码完成。原始像素缓冲区按调用借给 Rust，逐行跳过完全相同的数据，按 Go 的原有整数规则处理透明像素。混合格式、JPEG、16 位图像、特殊色彩模型和 EXIF 旋转继续用 Go 处理。

四轮未插桩比较按 Rust、Go、Go、Rust 的顺序执行，各轮 11 次。使用同一张 4,000 × 3,000 PNG 和一个变更像素。每轮从独立的回环服务及缓存开始。每次对照核对两端原件哈希、像素数量、变更边界和完整预览及差异数据，44 次均相同。各轮重新生成文件，比较时排除随生成时间变化的修改时间字段。

| 实际 `reviewImages` 请求 | 纯 Go | Rust 构建 | 耗时减少 |
| --- | ---: | ---: | ---: |
| 两轮共 22 次，中位数 | 683.36 ms | 213.12 ms | 68.81% |
| 两轮共 22 次，P95 | 798.45 ms | 375.72 ms | 52.94% |
| 两轮各自的中位数 | 609.34 / 726.93 ms | 212.59 / 237.52 ms | |

中位数加速 3.21 倍。测量覆盖回环 WebDAV 上的 PNG 冲突预览。缩略图图库、远程 WebDAV 延迟、macOS 界面和 Windows 仍需实测。

## 构建和验证

0.2.38 的 GitHub Actions 三端发行包使用 Rust 1.100.1，分别在目标系统验证 Go 与 Rust 输出。源码构建默认使用 Go。装有 Rust 1.85 或更高版本与对应目标标准库后，可启用 Rust 图像内核。Windows 交叉编译需安装 `x86_64-pc-windows-gnu` 目标与项目使用的 C 编译器。

```sh
HARBORLEAF_IMAGE_KERNELS=rust bash scripts/build-linux.sh
HARBORLEAF_IMAGE_KERNELS=rust bash scripts/build-app.sh
HARBORLEAF_IMAGE_KERNELS=rust bash scripts/build-windows.sh
```

Linux x86_64 可用下列命令单独运行比较与服务测试。

```sh
export HARBORLEAF_IMAGE_KERNELS=rust
source scripts/build-image-kernels.sh
build_image_kernels "$PWD" linux amd64
(cd Engine && go test -tags harborleaf_rust ./internal/imagecompare ./internal/store ./cmd/harborleaf-service)
```

比较测试覆盖带缩放、透明边缘、不可见 RGB 差异、带填充的行跨度、RGBA 和灰度，逐字节比较 Go 与 Rust 的预览和差异掩码。现有测试同时覆盖 EXIF 旋转及 16 位图像。

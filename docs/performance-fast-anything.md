# Harborleaf 性能实测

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

在装有 Rust 1.85 或更高版本且已安装目标标准库的环境执行。Linux 的正常打包入口可启用 Rust。macOS 构建脚本提供相同的开关，需在 macOS 上运行和验收。现有默认构建使用 Go 路径，Windows 构建也使用 Go。

```sh
HARBORLEAF_IMAGE_KERNELS=rust bash scripts/build-linux.sh
HARBORLEAF_IMAGE_KERNELS=rust bash scripts/build-app.sh
```

Linux x86_64 可用下列命令单独运行比较与服务测试。

```sh
export HARBORLEAF_IMAGE_KERNELS=rust
source scripts/build-image-kernels.sh
build_image_kernels "$PWD" linux amd64
(cd Engine && go test -tags harborleaf_rust ./internal/imagecompare ./internal/store ./cmd/harborleaf-service)
```

比较测试覆盖带缩放、透明边缘、不可见 RGB 差异、带填充的行跨度、RGBA 和灰度，逐字节比较 Go 与 Rust 的预览和差异掩码。现有测试同时覆盖 EXIF 旋转及 16 位图像。

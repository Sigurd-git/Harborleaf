# 第三方许可证与离线服务交付核对

核对日期：2026-10-14。范围为 Engine 固定 Go 依赖、现有 darwin/arm64 离线服务及打包脚本同时交付的 rclone 二进制。

**Engine 固定模块及 arm64 rclone buildinfo 中的 184 个额外固定 Go 模块，现均已按固定版本取得源码归档并核对 h1；含命名许可文件的模块已复制原文。** 完整 App 核对仍缺 rclone Go 1.26.9 工具链的精确声明核验及 amd64 架构核对。

## 依据与校验方法

- Engine/go.mod：Go 1.26.0，5 个直接要求、52 个 indirect 要求，共 57 个固定模块。
- Engine/go.sum：固定模块的 h1 校验值；额外校验条目单列，未据此推断为生产链接。
- `go version -m Engine/bin/harborleaf-service`：已有二进制由 go1.26.0、CGO_ENABLED=1 构建，darwin/arm64，48 个外部模块。
- `go version -m Vendor/rclone/arm64/rclone`：rclone v1.75.2，由 go1.26.9 构建，darwin/arm64，cmount 标签，242 个 dep 加主模块。
- 原文来自 `~/go/pkg/mod/<Go 转义模块名>@<版本>/`，与已下载的模块 ZIP 相应成员逐字节比较；ziphash 与 go.sum/二进制中的 h1 对比。
- 184 个额外固定模块通过独立临时 GOMODCACHE 使用 `go mod download -json` 下载；每个返回的 `Sum` 均与 rclone buildinfo 的预期 h1 相同。未运行 Go build、Go test、Go list，未修改 Engine 依赖或其 go.mod/go.sum。

版本号、h1、原始缓存路径、来源 ZIP URL、原文件名、复制后的 SHA-256 与文件字节数见 [manifest.json](../Vendor/licenses/manifest.json)。原文目录是 [Vendor/licenses/](../Vendor/licenses/README.md)。源 ZIP 地址记录固定版本来源；本次已实际从官方 Go module proxy 下载 184 个源码 ZIP。

## 打包脚本交接

主代理已将整个 Vendor/licenses/ 复制到 App 包中，保留嵌套目录和 MPL 源码归档。原有 RCLONE-LICENSE.txt 与缓存中 rclone v1.75.2 的 COPYING 字节相同，可继续作为 rclone 自身 MIT 文本的兼容入口。本任务未改打包脚本。 Engine 目前允许对固定的 rclone v1.75.2 使用本地源码补丁 `replace`；该局部补丁未改变此处记录的 rclone 核心 MIT 许可声明。

App 内以 ThirdPartyLicenses/README.md 和 manifest.json 为自包含索引；本文用于仓库核对，其相对链接只适用于仓库。

macOS 应用内更新使用 Sparkle。打包时从固定版本的官方归档复制许可证到 `ThirdPartyLicenses/Sparkle-LICENSE.txt`。[Sparkle 源码与许可证](https://github.com/sparkle-project/Sparkle)

## 需单独保留的声明

- **MPL-2.0**：Engine 的 hashicorp/errwrap v1.0.0、go-multierror v1.1.1 原文第 3.2 节包含 Executable Form 的 Source Code Form 提供要求。为便于离线取得源码，已附原始模块 ZIP；完整 rclone 的 golang-lru/v2 v2.0.7 也附源码，另保留 simplelru/LICENSE_list 的 BSD 声明。
- **YAML 混合许可**：gopkg.in/yaml.v3 的 LICENSE 明确区分 libyaml 移植文件的 MIT 与其余文件的 Apache；不是任选其一。原 LICENSE/NOTICE 均保留。rclone 的 go.yaml.in/yaml/v2 另有 LICENSE.libyaml，也保留。
- **NOTICE / PATENTS**：coreos、Prometheus 的 Apache NOTICE、go-nfs-client 的 BSD NOTICE，以及 Go x/* / protobuf 的 PATENTS 与各模块许可证一同复制；未用一个通用 LICENSE 替换。
- **SQLite**：go-sqlite3 包装层 MIT；其 sqlite3-binding.c 顶部记载 SQLite 3.50.4。C/H 中作者放弃版权的完整注释块原样节选，文件与行范围记录在 manifest 中，不另造一个标准许可证。
- **Go runtime 与嵌套声明**：Go 1.26.0 的 LICENSE/PATENTS、stdlib vendor 声明及 fiat-crypto 原文保留；Prometheus 内置 gddo、rclone 的 bisync/DLNA/wasmexec 和 testify 内置代码的许可证也保留。目录中部分嵌套声明是按源模块保守收集，不表示这些子包全部被离线服务链接。
- **双许可与 CC0**：http2curl COPYRIGHT 明确允许 Apache-2.0 OR MIT，两个原文都保留；zeebo/blake3 的 CC0-1.0 原文保留。

## Engine 固定依赖清单

“服务”列基于已有 arm64 二进制，不基于模块的 direct/indirect 标记推断。许可索引按原文，不替代整个子目录内的声明。

| 模块 | 固定版本 | go.mod | 服务 | 原文许可索引 | 原文目录 |
|---|---|---|---|---|---|
| `github.com/Microsoft/go-winio` | `v0.6.2` | indirect | 未见于当前构建 | MIT | [原文](../Vendor/licenses/go-modules/github.com/Microsoft/go-winio@v0.6.2) |
| `github.com/abbot/go-http-auth` | `v0.4.0` | indirect | 已链接 | Apache-2.0 | [原文](../Vendor/licenses/go-modules/github.com/abbot/go-http-auth@v0.4.0) |
| `github.com/adrg/xdg` | `v0.5.3` | indirect | 已链接 | MIT | [原文](../Vendor/licenses/go-modules/github.com/adrg/xdg@v0.5.3) |
| `github.com/beorn7/perks` | `v1.0.1` | indirect | 已链接 | MIT | [原文](../Vendor/licenses/go-modules/github.com/beorn7/perks@v1.0.1) |
| `github.com/cespare/xxhash/v2` | `v2.3.0` | indirect | 已链接 | MIT | [原文](../Vendor/licenses/go-modules/github.com/cespare/xxhash/v2@v2.3.0) |
| `github.com/clipperhouse/uax29/v2` | `v2.7.0` | indirect | 已链接 | MIT | [原文](../Vendor/licenses/go-modules/github.com/clipperhouse/uax29/v2@v2.7.0) |
| `github.com/coreos/go-semver` | `v0.3.1` | indirect | 已链接 | Apache-2.0 | [原文](../Vendor/licenses/go-modules/github.com/coreos/go-semver@v0.3.1) |
| `github.com/coreos/go-systemd/v22` | `v22.6.0` | indirect | 已链接 | Apache-2.0 | [原文](../Vendor/licenses/go-modules/github.com/coreos/go-systemd/v22@v22.6.0) |
| `github.com/ebitengine/purego` | `v0.10.1` | indirect | 已链接 | Apache-2.0 | [原文](../Vendor/licenses/go-modules/github.com/ebitengine/purego@v0.10.1) |
| `github.com/go-chi/chi/v5` | `v5.3.1` | indirect | 已链接 | MIT | [原文](../Vendor/licenses/go-modules/github.com/go-chi/chi/v5@v5.3.1) |
| `github.com/go-darwin/apfs` | `v0.0.0-20211011131704-f84b94dbf348` | indirect | 未见于当前构建 | BSD-3-Clause | [原文](../Vendor/licenses/go-modules/github.com/go-darwin/apfs@v0.0.0-20211011131704-f84b94dbf348) |
| `github.com/go-git/go-billy/v5` | `v5.9.0` | direct | 已链接 | Apache-2.0 | [原文](../Vendor/licenses/go-modules/github.com/go-git/go-billy/v5@v5.9.0) |
| `github.com/go-ole/go-ole` | `v1.3.0` | indirect | 未见于当前构建 | MIT | [原文](../Vendor/licenses/go-modules/github.com/go-ole/go-ole@v1.3.0) |
| `github.com/hashicorp/errwrap` | `v1.0.0` | indirect | 已链接 | MPL-2.0 | [原文](../Vendor/licenses/go-modules/github.com/hashicorp/errwrap@v1.0.0) |
| `github.com/hashicorp/go-multierror` | `v1.1.1` | indirect | 已链接 | MPL-2.0 | [原文](../Vendor/licenses/go-modules/github.com/hashicorp/go-multierror@v1.1.1) |
| `github.com/jlaffaye/ftp` | `v0.2.1-0.20251026020404-6602e981a1bb` | indirect | 已链接 | ISC-style (original wording retained) | [原文](../Vendor/licenses/go-modules/github.com/jlaffaye/ftp@v0.2.1-0.20251026020404-6602e981a1bb) |
| `github.com/jzelinskie/whirlpool` | `v0.0.0-20201016144138-0675e54bb004` | indirect | 已链接 | BSD-3-Clause | [原文](../Vendor/licenses/go-modules/github.com/jzelinskie/whirlpool@v0.0.0-20201016144138-0675e54bb004) |
| `github.com/klauspost/cpuid/v2` | `v2.4.0` | indirect | 已链接 | MIT | [原文](../Vendor/licenses/go-modules/github.com/klauspost/cpuid/v2@v2.4.0) |
| `github.com/kr/fs` | `v0.1.0` | indirect | 已链接 | BSD-3-Clause | [原文](../Vendor/licenses/go-modules/github.com/kr/fs@v0.1.0) |
| `github.com/lufia/plan9stats` | `v0.0.0-20260627054121-477a66015f15` | indirect | 未见于当前构建 | BSD-3-Clause | [原文](../Vendor/licenses/go-modules/github.com/lufia/plan9stats@v0.0.0-20260627054121-477a66015f15) |
| `github.com/mattn/go-colorable` | `v0.1.15` | indirect | 已链接 | MIT | [原文](../Vendor/licenses/go-modules/github.com/mattn/go-colorable@v0.1.15) |
| `github.com/mattn/go-isatty` | `v0.0.23` | indirect | 已链接 | MIT | [原文](../Vendor/licenses/go-modules/github.com/mattn/go-isatty@v0.0.23) |
| `github.com/mattn/go-runewidth` | `v0.0.24` | indirect | 已链接 | MIT | [原文](../Vendor/licenses/go-modules/github.com/mattn/go-runewidth@v0.0.24) |
| `github.com/mattn/go-sqlite3` | `v1.14.32` | direct | 已链接 | MIT | [原文](../Vendor/licenses/go-modules/github.com/mattn/go-sqlite3@v1.14.32) |
| `github.com/mitchellh/go-homedir` | `v1.1.0` | indirect | 已链接 | MIT | [原文](../Vendor/licenses/go-modules/github.com/mitchellh/go-homedir@v1.1.0) |
| `github.com/munnerz/goautoneg` | `v0.0.0-20191010083416-a7dc8b61c822` | indirect | 已链接 | BSD-3-Clause | [原文](../Vendor/licenses/go-modules/github.com/munnerz/goautoneg@v0.0.0-20191010083416-a7dc8b61c822) |
| `github.com/peterh/liner` | `v1.2.2` | indirect | 已链接 | MIT | [原文](../Vendor/licenses/go-modules/github.com/peterh/liner@v1.2.2) |
| `github.com/pkg/sftp` | `v1.13.11` | indirect | 已链接 | BSD-2-Clause | [原文](../Vendor/licenses/go-modules/github.com/pkg/sftp@v1.13.11) |
| `github.com/pkg/xattr` | `v0.4.12` | indirect | 未见于当前构建 | BSD-2-Clause | [原文](../Vendor/licenses/go-modules/github.com/pkg/xattr@v0.4.12) |
| `github.com/power-devops/perfstat` | `v0.0.0-20240221224432-82ca36839d55` | indirect | 未见于当前构建 | MIT | [原文](../Vendor/licenses/go-modules/github.com/power-devops/perfstat@v0.0.0-20240221224432-82ca36839d55) |
| `github.com/prometheus/client_golang` | `v1.23.2` | indirect | 已链接 | Apache-2.0 | [原文](../Vendor/licenses/go-modules/github.com/prometheus/client_golang@v1.23.2) |
| `github.com/prometheus/client_model` | `v0.6.2` | indirect | 已链接 | Apache-2.0 | [原文](../Vendor/licenses/go-modules/github.com/prometheus/client_model@v0.6.2) |
| `github.com/prometheus/common` | `v0.70.0` | indirect | 已链接 | Apache-2.0 | [原文](../Vendor/licenses/go-modules/github.com/prometheus/common@v0.70.0) |
| `github.com/prometheus/procfs` | `v0.21.1` | indirect | 未见于当前构建 | Apache-2.0 | [原文](../Vendor/licenses/go-modules/github.com/prometheus/procfs@v0.21.1) |
| `github.com/rasky/go-xdr` | `v0.0.0-20170124162913-1a41d1a06c93` | indirect | 已链接 | ISC-style (original wording retained) | [原文](../Vendor/licenses/go-modules/github.com/rasky/go-xdr@v0.0.0-20170124162913-1a41d1a06c93) |
| `github.com/rclone/rclone` | `v1.75.2` | direct | 已链接 | MIT | [原文](../Vendor/licenses/go-modules/github.com/rclone/rclone@v1.75.2) |
| `github.com/shirou/gopsutil/v4` | `v4.26.6` | indirect | 已链接 | BSD-3-Clause | [原文](../Vendor/licenses/go-modules/github.com/shirou/gopsutil/v4@v4.26.6) |
| `github.com/spf13/pflag` | `v1.0.10` | indirect | 已链接 | BSD-3-Clause | [原文](../Vendor/licenses/go-modules/github.com/spf13/pflag@v1.0.10) |
| `github.com/tklauser/go-sysconf` | `v0.4.0` | indirect | 已链接 | BSD-3-Clause | [原文](../Vendor/licenses/go-modules/github.com/tklauser/go-sysconf@v0.4.0) |
| `github.com/tklauser/numcpus` | `v0.12.0` | indirect | 未见于当前构建 | Apache-2.0 | [原文](../Vendor/licenses/go-modules/github.com/tklauser/numcpus@v0.12.0) |
| `github.com/willscott/go-nfs` | `v0.0.4` | direct | 已链接 | Apache-2.0 | [原文](../Vendor/licenses/go-modules/github.com/willscott/go-nfs@v0.0.4) |
| `github.com/willscott/go-nfs-client` | `v0.0.0-20251022144359-801f10d98886` | direct | 已链接 | BSD-2-Clause | [原文](../Vendor/licenses/go-modules/github.com/willscott/go-nfs-client@v0.0.0-20251022144359-801f10d98886) |
| `github.com/xanzy/ssh-agent` | `v0.3.3` | indirect | 已链接 | Apache-2.0 | [原文](../Vendor/licenses/go-modules/github.com/xanzy/ssh-agent@v0.3.3) |
| `github.com/youmark/pkcs8` | `v0.0.0-20240726163527-a2c0da244d78` | indirect | 已链接 | MIT | [原文](../Vendor/licenses/go-modules/github.com/youmark/pkcs8@v0.0.0-20240726163527-a2c0da244d78) |
| `github.com/yusufpapurcu/wmi` | `v1.2.4` | indirect | 未见于当前构建 | MIT | [原文](../Vendor/licenses/go-modules/github.com/yusufpapurcu/wmi@v1.2.4) |
| `github.com/zeebo/blake3` | `v0.2.4` | indirect | 已链接 | CC0-1.0 | [原文](../Vendor/licenses/go-modules/github.com/zeebo/blake3@v0.2.4) |
| `github.com/zeebo/xxh3` | `v1.1.0` | indirect | 已链接 | BSD-2-Clause | [原文](../Vendor/licenses/go-modules/github.com/zeebo/xxh3@v1.1.0) |
| `golang.org/x/crypto` | `v0.57.0` | indirect | 已链接 | BSD-3-Clause | [原文](../Vendor/licenses/go-modules/golang.org/x/crypto@v0.57.0) |
| `golang.org/x/net` | `v0.60.0` | indirect | 已链接 | BSD-3-Clause | [原文](../Vendor/licenses/go-modules/golang.org/x/net@v0.60.0) |
| `golang.org/x/sync` | `v0.23.0` | indirect | 已链接 | BSD-3-Clause | [原文](../Vendor/licenses/go-modules/golang.org/x/sync@v0.23.0) |
| `golang.org/x/sys` | `v0.48.0` | indirect | 已链接 | BSD-3-Clause | [原文](../Vendor/licenses/go-modules/golang.org/x/sys@v0.48.0) |
| `golang.org/x/term` | `v0.46.0` | indirect | 已链接 | BSD-3-Clause | [原文](../Vendor/licenses/go-modules/golang.org/x/term@v0.46.0) |
| `golang.org/x/text` | `v0.42.0` | indirect | 已链接 | BSD-3-Clause | [原文](../Vendor/licenses/go-modules/golang.org/x/text@v0.42.0) |
| `golang.org/x/time` | `v0.15.0` | indirect | 已链接 | BSD-3-Clause | [原文](../Vendor/licenses/go-modules/golang.org/x/time@v0.15.0) |
| `google.golang.org/protobuf` | `v1.36.12` | indirect | 已链接 | BSD-3-Clause | [原文](../Vendor/licenses/go-modules/google.golang.org/protobuf@v1.36.12) |
| `gopkg.in/yaml.v3` | `v3.0.1` | indirect | 已链接 | MIT AND Apache-2.0 (file-specific) | [原文](../Vendor/licenses/go-modules/gopkg.in/yaml.v3@v3.0.1) |
| `moul.io/http2curl/v2` | `v2.3.0` | indirect | 已链接 | Apache-2.0 OR MIT | [原文](../Vendor/licenses/go-modules/moul.io/http2curl/v2@v2.3.0) |

## 非当前离线服务依赖与测试范围

go.mod 固定但未见于当前离线服务构建信息的 9 个模块是：`github.com/Microsoft/go-winio`、`github.com/go-darwin/apfs`、`github.com/go-ole/go-ole`、`github.com/lufia/plan9stats`、`github.com/pkg/xattr`、`github.com/power-devops/perfstat`、`github.com/prometheus/procfs`、`github.com/tklauser/numcpus`、`github.com/yusufpapurcu/wmi`。它们不是一概“测试依赖”：其中含平台相关库或 rclone 的其他路径；许可证仍全部保留。apfs/xattr 等在完整 rclone 构建中出现，不能因服务未链接而从 App 许可证中排除。

go-nfs-client 虽也由 NFS 测试直接引用，其 xdr 包被 go-nfs 生产路径使用，而且确实列于离线服务构建信息，故作为生产依赖收集。

go.sum 另有 18 个完整源码校验条目未列在当前 go.mod；其中 10 个出现在完整 rclone 构建中并已保留许可证。其余 8 个未见于任一现有生产二进制，属于测试/历史校验候选；不据 checksum 单独认定被打包：

| go.sum 额外模块 | 版本 | 完整 rclone |
|---|---|---|
| `github.com/Max-Sum/base32768` | `v0.0.0-20230304063302-18e6ce5945fd` | 已链接；原文已保留 |
| `github.com/google/go-cmp` | `v0.7.0` | 当前两个二进制未见 |
| `github.com/google/uuid` | `v1.6.0` | 已链接；原文已保留 |
| `github.com/hashicorp/golang-lru/v2` | `v2.0.7` | 已链接；原文已保留 |
| `github.com/kr/pretty` | `v0.3.1` | 当前两个二进制未见 |
| `github.com/kr/text` | `v0.2.0` | 当前两个二进制未见 |
| `github.com/lanrat/extsort` | `v1.4.2` | 已链接；原文已保留 |
| `github.com/rfjakob/eme` | `v1.2.0` | 已链接；原文已保留 |
| `github.com/rogpeppe/go-internal` | `v1.15.0` | 当前两个二进制未见 |
| `github.com/stretchr/testify` | `v1.12.1` | 已链接；原文已保留 |
| `github.com/unknwon/goconfig` | `v1.0.0` | 已链接；原文已保留 |
| `github.com/zeebo/assert` | `v1.3.0` | 当前两个二进制未见 |
| `github.com/zeebo/pcg` | `v1.0.1` | 当前两个二进制未见 |
| `go.uber.org/goleak` | `v1.3.0` | 当前两个二进制未见 |
| `go.yaml.in/yaml/v2` | `v2.4.4` | 已链接；原文已保留 |
| `go.yaml.in/yaml/v3` | `v3.0.5` | 已链接；原文已保留 |
| `gopkg.in/check.v1` | `v1.0.0-20201130134442-10cb98267c6c` | 当前两个二进制未见 |
| `gopkg.in/natefinch/lumberjack.v2` | `v2.2.1` | 已链接；原文已保留 |

Python fixture 由 pyproject.toml 明确声明为不随 App 交付；build-app.sh 没有复制 .venv、脚本或 Python。uv.lock 固定的四个直接依赖与本地安装元数据一致：

| 测试依赖 | uv.lock / 本地版本 | 本地原文或元数据 |
|---|---|---|
| asyncssh | 2.24.1 | dist-info/licenses/LICENSE；元数据 `EPL-2.0 OR GPL-2.0-or-later` |
| cheroot | 11.1.2 | dist-info/LICENSE.md；原文为 BSD-3-Clause |
| pyftpdlib | 2.2.0 | dist-info/licenses/LICENSE；原文为 MIT |
| wsgidav | 4.3.5 | dist-info/LICENSE；元数据 MIT |

Python 传递依赖也不在本次生产交付目录；如果以后打包 fixture、解释器或其环境，需按 uv.lock 另做全量原文收集。Swift Package.swift 没有第三方 Swift Package 依赖。当前 otool -L 所列 macOS 系统库/框架没有被拷入 App；本任务未核对 Apple/Swift 工具链运行库的全部发布声明。

## 明确缺项与更新边界

1. **完整 rclone 的 184 个额外固定模块源码已取得。** `go mod download -json` 返回的 184 个 `Sum` 全部与 rclone arm64 二进制 buildinfo 的 h1 一致。扫描归档后，183 个模块找到 LICENSE/LICENCE/COPYING/NOTICE/COPYRIGHT/PATENTS 命名文件，共 222 个原始文件已逐字节复制；一个模块没有这类命名文件，manifest 记录为无命名许可文件。模块级来源、h1、文件路径、SHA-256 和字节数见 [manifest.json](../Vendor/licenses/manifest.json)。
2. **MPL 源码归档已补齐。** 除既有 3 个归档，本次从固定模块源码中发现 5 个带 MPL 原文的模块，并将其原始 ZIP 一并保留在 `Vendor/licenses/sources/`；许可原文和来源记录见 manifest。
3. **rclone 的 Go 1.26.9 工具链声明仍未完成精确核验。** 本轮 Engine 服务实际使用 Go 1.26.0 构建，其声明不能代替 rclone 构建所报的 go1.26.9。本次官方 `go1.26.9` tag/source 验证失败；精确源码和其中 runtime、stdlib、vendor 声明均未完成官方核验。此项按未验证限制记录，manifest 不把 go1.26.0 文件标为 go1.26.9。
4. **amd64 尚未核对。** 本地只有 arm64 rclone；不能据 arm64 元数据保证另一架构的依赖和嵌套声明完全相同。
5. **命名许可证扫描不是全源码审计。** 已取得命名许可文件及前述指定内嵌声明；没有声称穷尽所有源码头、生成数据及其他工具链版权来源。
6. **新构建需复核。** 更换 go.mod/go.sum、rclone、工具链、架构或构建标签后，比较 manifest 输入哈希和新二进制 `go version -m`，更新原文集及范围。

### 完整 rclone 固定模块来源

184 个模块的精确版本、proxy 归档 URL、buildinfo h1、归档中许可文件及其原始 SHA-256 均逐项记录在 manifest.json。对应模块原文位于 `Vendor/licenses/go-modules/<module>@<version>/`；含 MPL 声明的五个固定版本源码 ZIP 位于 `Vendor/licenses/sources/`。`github.com/sorairolake/lzip-go@v0.3.8` 没有命名 LICENSE；仅附带 README 的 CC-BY-4.0 SPDX 文件标记、README 中 Apache-2.0 OR MIT 的包许可说明、16 个 Go 文件共同的 Apache-2.0 OR MIT SPDX 头，以及测试数据 README 的 CC-BY-4.0 SPDX 头。这些均作为逐字节源码摘录保留，详见该模块目录下独立 manifest；没有另造命名许可证文件。

## 后续轻量核对

对照 manifest.json 的 SHA-256 检查原文副本；MPL 源码 ZIP 与缓存归档应字节一致。确认 App 的 ThirdPartyLicenses 子目录在签名前复制，并在包内可读取 README/manifest、模块原文和源码 ZIP。go1.26.9 精确工具链声明和 amd64 核对完成前，保留此未完成状态。

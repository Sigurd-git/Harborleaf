# Harborleaf 第三方许可证原文

核对日期：2026-10-14。此目录保留从固定版本 Go 模块缓存取得的原始许可证、NOTICE、PATENTS 和指定源码中的内嵌声明。

Engine 的 57 个固定模块均已取得原文；现有 darwin/arm64 离线服务链接其中 48 个。目录还保留完整 rclone arm64 二进制所记录的 184 个额外固定 Go 模块声明；所有模块归档的 h1 均与二进制 buildinfo 匹配。

**完整 App 的许可证核对尚未完成。** rclone 的 go1.26.9 runtime/stdlib/vendor 声明仍未完成精确核验；现有 go1.26.0 声明不作为替代。本次官方 tag/source 验证失败，精确版本源码与全部声明均未完成核验。amd64 二进制也尚未核对。

原文以二进制方式复制，未改版权年份、换行或编码。go-nfs-client 的许可证含非 UTF-8 字节，保留原文件，不做字符替换。每个模块的版本、Go h1、来源 ZIP、ZIP 内许可文件路径、SHA-256 和字节数均在 manifest.json 中。原始文件按字节复制。

## MPL 模块源码

sources/ 中现有八个 ZIP 是 Go 模块 proxy 返回的原始源码归档，保留模块目录结构。五个本次补入的归档来自含 MPL 原文的固定 rclone 模块；另三个是既有 Engine/rclone MPL 模块源码。解压即可取得相应 Source Code Form；许可证文本也保留于 go-modules/ 内。

## 本目录文件

- go-modules/：按模块名@固定版本组织的许可证、版权声明、NOTICE 和 PATENTS；包含原模块提供的嵌套声明。
- embedded-notices/sqlite3/：SQLite 3.50.4 C/H 源码中的完整版权声明注释块，原字节节选。
- go-runtime/go1.26.0/：离线服务构建工具链的 LICENSE/PATENTS、stdlib vendor 声明与 fiat-crypto 声明；不代表 rclone 使用的 go1.26.9。
- sources/：上述 MPL 模块的原始源码 ZIP。
- manifest.json：逐模块及逐文件来源、校验值、链接范围和未完成的工具链/架构核对项。

## 已取得的模块声明

下列许可名称是原文阅读索引，不替代原文。一个模块可能有其他文件专用声明，必须保留整个模块子目录。

| 模块 | 固定版本 | 原文许可索引 | 当前离线服务 |
|---|---|---|---|
| [github.com/Max-Sum/base32768](go-modules/github.com/Max-Sum/base32768@v0.0.0-20230304063302-18e6ce5945fd) | `v0.0.0-20230304063302-18e6ce5945fd` | MIT | 仅完整 rclone |
| [github.com/Microsoft/go-winio](go-modules/github.com/Microsoft/go-winio@v0.6.2) | `v0.6.2` | MIT | go.mod 固定但未链接 |
| [github.com/abbot/go-http-auth](go-modules/github.com/abbot/go-http-auth@v0.4.0) | `v0.4.0` | Apache-2.0 | 已链接 |
| [github.com/adrg/xdg](go-modules/github.com/adrg/xdg@v0.5.3) | `v0.5.3` | MIT | 已链接 |
| [github.com/beorn7/perks](go-modules/github.com/beorn7/perks@v1.0.1) | `v1.0.1` | MIT | 已链接 |
| [github.com/cespare/xxhash/v2](go-modules/github.com/cespare/xxhash/v2@v2.3.0) | `v2.3.0` | MIT | 已链接 |
| [github.com/clipperhouse/uax29/v2](go-modules/github.com/clipperhouse/uax29/v2@v2.7.0) | `v2.7.0` | MIT | 已链接 |
| [github.com/coreos/go-semver](go-modules/github.com/coreos/go-semver@v0.3.1) | `v0.3.1` | Apache-2.0 | 已链接 |
| [github.com/coreos/go-systemd/v22](go-modules/github.com/coreos/go-systemd/v22@v22.6.0) | `v22.6.0` | Apache-2.0 | 已链接 |
| [github.com/ebitengine/purego](go-modules/github.com/ebitengine/purego@v0.10.1) | `v0.10.1` | Apache-2.0 | 已链接 |
| [github.com/go-chi/chi/v5](go-modules/github.com/go-chi/chi/v5@v5.3.1) | `v5.3.1` | MIT | 已链接 |
| [github.com/go-darwin/apfs](go-modules/github.com/go-darwin/apfs@v0.0.0-20211011131704-f84b94dbf348) | `v0.0.0-20211011131704-f84b94dbf348` | BSD-3-Clause | go.mod 固定但未链接 |
| [github.com/go-git/go-billy/v5](go-modules/github.com/go-git/go-billy/v5@v5.9.0) | `v5.9.0` | Apache-2.0 | 已链接 |
| [github.com/go-ole/go-ole](go-modules/github.com/go-ole/go-ole@v1.3.0) | `v1.3.0` | MIT | go.mod 固定但未链接 |
| [github.com/google/uuid](go-modules/github.com/google/uuid@v1.6.0) | `v1.6.0` | BSD-3-Clause | 仅完整 rclone |
| [github.com/hashicorp/errwrap](go-modules/github.com/hashicorp/errwrap@v1.0.0) | `v1.0.0` | MPL-2.0 | 已链接 |
| [github.com/hashicorp/go-multierror](go-modules/github.com/hashicorp/go-multierror@v1.1.1) | `v1.1.1` | MPL-2.0 | 已链接 |
| [github.com/hashicorp/golang-lru/v2](go-modules/github.com/hashicorp/golang-lru/v2@v2.0.7) | `v2.0.7` | MPL-2.0; BSD-3-Clause for simplelru/list.go | 仅完整 rclone |
| [github.com/jlaffaye/ftp](go-modules/github.com/jlaffaye/ftp@v0.2.1-0.20251026020404-6602e981a1bb) | `v0.2.1-0.20251026020404-6602e981a1bb` | ISC-style (original wording retained) | 已链接 |
| [github.com/jzelinskie/whirlpool](go-modules/github.com/jzelinskie/whirlpool@v0.0.0-20201016144138-0675e54bb004) | `v0.0.0-20201016144138-0675e54bb004` | BSD-3-Clause | 已链接 |
| [github.com/klauspost/cpuid/v2](go-modules/github.com/klauspost/cpuid/v2@v2.4.0) | `v2.4.0` | MIT | 已链接 |
| [github.com/kr/fs](go-modules/github.com/kr/fs@v0.1.0) | `v0.1.0` | BSD-3-Clause | 已链接 |
| [github.com/lanrat/extsort](go-modules/github.com/lanrat/extsort@v1.4.2) | `v1.4.2` | Apache-2.0 | 仅完整 rclone |
| [github.com/lufia/plan9stats](go-modules/github.com/lufia/plan9stats@v0.0.0-20260627054121-477a66015f15) | `v0.0.0-20260627054121-477a66015f15` | BSD-3-Clause | go.mod 固定但未链接 |
| [github.com/mattn/go-colorable](go-modules/github.com/mattn/go-colorable@v0.1.15) | `v0.1.15` | MIT | 已链接 |
| [github.com/mattn/go-isatty](go-modules/github.com/mattn/go-isatty@v0.0.23) | `v0.0.23` | MIT | 已链接 |
| [github.com/mattn/go-runewidth](go-modules/github.com/mattn/go-runewidth@v0.0.24) | `v0.0.24` | MIT | 已链接 |
| [github.com/mattn/go-sqlite3](go-modules/github.com/mattn/go-sqlite3@v1.14.32) | `v1.14.32` | MIT | 已链接 |
| [github.com/mitchellh/go-homedir](go-modules/github.com/mitchellh/go-homedir@v1.1.0) | `v1.1.0` | MIT | 已链接 |
| [github.com/munnerz/goautoneg](go-modules/github.com/munnerz/goautoneg@v0.0.0-20191010083416-a7dc8b61c822) | `v0.0.0-20191010083416-a7dc8b61c822` | BSD-3-Clause | 已链接 |
| [github.com/peterh/liner](go-modules/github.com/peterh/liner@v1.2.2) | `v1.2.2` | MIT | 已链接 |
| [github.com/pkg/sftp](go-modules/github.com/pkg/sftp@v1.13.11) | `v1.13.11` | BSD-2-Clause | 已链接 |
| [github.com/pkg/xattr](go-modules/github.com/pkg/xattr@v0.4.12) | `v0.4.12` | BSD-2-Clause | go.mod 固定但未链接 |
| [github.com/power-devops/perfstat](go-modules/github.com/power-devops/perfstat@v0.0.0-20240221224432-82ca36839d55) | `v0.0.0-20240221224432-82ca36839d55` | MIT | go.mod 固定但未链接 |
| [github.com/prometheus/client_golang](go-modules/github.com/prometheus/client_golang@v1.23.2) | `v1.23.2` | Apache-2.0 | 已链接 |
| [github.com/prometheus/client_model](go-modules/github.com/prometheus/client_model@v0.6.2) | `v0.6.2` | Apache-2.0 | 已链接 |
| [github.com/prometheus/common](go-modules/github.com/prometheus/common@v0.70.0) | `v0.70.0` | Apache-2.0 | 已链接 |
| [github.com/prometheus/procfs](go-modules/github.com/prometheus/procfs@v0.21.1) | `v0.21.1` | Apache-2.0 | go.mod 固定但未链接 |
| [github.com/rasky/go-xdr](go-modules/github.com/rasky/go-xdr@v0.0.0-20170124162913-1a41d1a06c93) | `v0.0.0-20170124162913-1a41d1a06c93` | ISC-style (original wording retained) | 已链接 |
| [github.com/rclone/rclone](go-modules/github.com/rclone/rclone@v1.75.2) | `v1.75.2` | MIT | 已链接 |
| [github.com/rfjakob/eme](go-modules/github.com/rfjakob/eme@v1.2.0) | `v1.2.0` | MIT | 仅完整 rclone |
| [github.com/shirou/gopsutil/v4](go-modules/github.com/shirou/gopsutil/v4@v4.26.6) | `v4.26.6` | BSD-3-Clause | 已链接 |
| [github.com/spf13/pflag](go-modules/github.com/spf13/pflag@v1.0.10) | `v1.0.10` | BSD-3-Clause | 已链接 |
| [github.com/stretchr/testify](go-modules/github.com/stretchr/testify@v1.12.1) | `v1.12.1` | MIT; BSD notices for internal/difflib and internal/spew | 仅完整 rclone |
| [github.com/tklauser/go-sysconf](go-modules/github.com/tklauser/go-sysconf@v0.4.0) | `v0.4.0` | BSD-3-Clause | 已链接 |
| [github.com/tklauser/numcpus](go-modules/github.com/tklauser/numcpus@v0.12.0) | `v0.12.0` | Apache-2.0 | go.mod 固定但未链接 |
| [github.com/unknwon/goconfig](go-modules/github.com/unknwon/goconfig@v1.0.0) | `v1.0.0` | Apache-2.0 | 仅完整 rclone |
| [github.com/willscott/go-nfs](go-modules/github.com/willscott/go-nfs@v0.0.4) | `v0.0.4` | Apache-2.0 | 已链接 |
| [github.com/willscott/go-nfs-client](go-modules/github.com/willscott/go-nfs-client@v0.0.0-20251022144359-801f10d98886) | `v0.0.0-20251022144359-801f10d98886` | BSD-2-Clause | 已链接 |
| [github.com/xanzy/ssh-agent](go-modules/github.com/xanzy/ssh-agent@v0.3.3) | `v0.3.3` | Apache-2.0 | 已链接 |
| [github.com/youmark/pkcs8](go-modules/github.com/youmark/pkcs8@v0.0.0-20240726163527-a2c0da244d78) | `v0.0.0-20240726163527-a2c0da244d78` | MIT | 已链接 |
| [github.com/yusufpapurcu/wmi](go-modules/github.com/yusufpapurcu/wmi@v1.2.4) | `v1.2.4` | MIT | go.mod 固定但未链接 |
| [github.com/zeebo/blake3](go-modules/github.com/zeebo/blake3@v0.2.4) | `v0.2.4` | CC0-1.0 | 已链接 |
| [github.com/zeebo/xxh3](go-modules/github.com/zeebo/xxh3@v1.1.0) | `v1.1.0` | BSD-2-Clause | 已链接 |
| [go.yaml.in/yaml/v2](go-modules/go.yaml.in/yaml/v2@v2.4.4) | `v2.4.4` | MIT AND Apache-2.0 (file-specific) | 仅完整 rclone |
| [go.yaml.in/yaml/v3](go-modules/go.yaml.in/yaml/v3@v3.0.5) | `v3.0.5` | Apache-2.0 | 仅完整 rclone |
| [golang.org/x/crypto](go-modules/golang.org/x/crypto@v0.57.0) | `v0.57.0` | BSD-3-Clause | 已链接 |
| [golang.org/x/net](go-modules/golang.org/x/net@v0.60.0) | `v0.60.0` | BSD-3-Clause | 已链接 |
| [golang.org/x/sync](go-modules/golang.org/x/sync@v0.23.0) | `v0.23.0` | BSD-3-Clause | 已链接 |
| [golang.org/x/sys](go-modules/golang.org/x/sys@v0.48.0) | `v0.48.0` | BSD-3-Clause | 已链接 |
| [golang.org/x/term](go-modules/golang.org/x/term@v0.46.0) | `v0.46.0` | BSD-3-Clause | 已链接 |
| [golang.org/x/text](go-modules/golang.org/x/text@v0.42.0) | `v0.42.0` | BSD-3-Clause | 已链接 |
| [golang.org/x/time](go-modules/golang.org/x/time@v0.15.0) | `v0.15.0` | BSD-3-Clause | 已链接 |
| [google.golang.org/protobuf](go-modules/google.golang.org/protobuf@v1.36.12) | `v1.36.12` | BSD-3-Clause | 已链接 |
| [gopkg.in/natefinch/lumberjack.v2](go-modules/gopkg.in/natefinch/lumberjack.v2@v2.2.1) | `v2.2.1` | MIT | 仅完整 rclone |
| [gopkg.in/yaml.v3](go-modules/gopkg.in/yaml.v3@v3.0.1) | `v3.0.1` | MIT AND Apache-2.0 (file-specific) | 已链接 |
| [moul.io/http2curl/v2](go-modules/moul.io/http2curl/v2@v2.3.0) | `v2.3.0` | Apache-2.0 OR MIT | 已链接 |

## 测试与系统组件

本目录没有打包 Python fixture、其解释器或依赖；scripts/build-app.sh 未复制这些文件。Swift Package.swift 没有外部包依赖。otool -L 显示当前两个 Go 二进制只动态链接 macOS 系统库/框架；系统库未复制进 App。本目录不声称覆盖 Apple/Swift 工具链运行库的全部发布声明。

更新 Engine 固定版本、rclone 二进制、目标架构或工具链后，需重新核对构建信息与 manifest.json；go.sum 中出现一个条目本身不表示它被生产二进制链接。

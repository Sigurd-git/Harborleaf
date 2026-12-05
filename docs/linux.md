# Harborleaf Linux 命令行

本页介绍命令行用法。[Linux 桌面版](linux-gui.md)使用同一个引擎。

命令行客户端在前台运行，为当前连接提供回环 NFSv3 服务。使用个人电脑或隔离的虚拟机。本机能访问该端口的其他用户也能请求文件；控制接口的令牌只保护管理操作。配置和缓存都应放在用户自己的目录。

<a id="install-package"></a>
## 从 Release 安装

在 [GitHub Releases](https://github.com/Sigurd-git/Harborleaf/releases) 的同一版本下载 `-linux-x86_64.tar.gz` 和 `SHA256SUMS.txt`。发布包在 Ubuntu 24.04 x86_64 上构建和验证。运行时需要系统 NFS 客户端，在 Debian / Ubuntu 上安装 `nfs-common`，在 Fedora 上安装 `nfs-utils`。

在下载目录运行以下命令。安装其他版本时替换第一行的版本号。

```sh
package=Harborleaf-0.2.22-linux-x86_64
grep -F "  $package.tar.gz" SHA256SUMS.txt | sha256sum --check &&
  tar -xzf "$package.tar.gz" &&
  install -Dm755 "$package/harborleaf" "$HOME/.local/bin/harborleaf"
export PATH="$HOME/.local/bin:$PATH"
```

## 从源码构建

安装 Go 1.26.0、C 编译器、Python 3.11 或更新版本（构建时核对许可证）和 Linux NFS 客户端。在 Debian / Ubuntu 上系统包为 `build-essential` 和 `nfs-common`，在 Fedora 上为 `gcc` 和 `nfs-utils`。SQLite 随 Go 驱动编译。在源码根目录运行：

```sh
bash scripts/build-linux.sh
mkdir -p "$HOME/.local/bin"
install -m 755 dist/linux/harborleaf "$HOME/.local/bin/harborleaf"
export PATH="$HOME/.local/bin:$PATH"
```

## 建立连接

从更名前的版本迁移时，先用旧客户端完成上传，或把未同步文件和冲突副本复制到挂载目录以外并核对内容。卸载后停止旧服务，备份旧配置文件和数据目录。Harborleaf 使用新的默认数据目录。按以下步骤新建连接后，核对远端文件，再恢复需要离线保留的内容。迁移期间请保留旧备份。

下面的地址是示例。换成自己的 WebDAV 根地址和用户名。密码通过终端提示输入。每份配置对应一个卷，创建命令只写新文件。

```sh
mkdir -p -m 700 "$HOME/.config/harborleaf"
profile="$HOME/.config/harborleaf/work.json"
harborleaf init --type webdav --user demo --password "$profile" https://dav.example.org/files/
harborleaf serve "$profile"
```

SFTP 可以使用已加载到 ssh-agent 的密钥。先通过可信渠道核对服务器公钥并将其加入 OpenSSH 的 known_hosts，然后用 `harborleaf init --type sftp --user demo --root documents "$profile" sftp.example.org` 创建配置。密码登录加 `--password`。显式 TLS 的 FTP 使用 `--type ftps`，明文 FTP 使用 `--type ftp`。`--port` 可指定 FTP/SFTP 的远端端口。`--read-only` 可创建只读连接。每个同时运行的连接使用不同的 `--nfs-port` 和 `--control-port`。

## 挂载与离线使用

在第二个终端设置同一配置路径，并确认 `status` 中的 `initialized` 为 true。首次使用需要连上远端。保留第一个终端中的服务，再挂载到一个空目录。以下命令使用默认 NFS 端口：

```sh
profile="$HOME/.config/harborleaf/work.json"
harborleaf status "$profile"
mkdir -p "$HOME/Harborleaf/work"
sudo mount -t nfs -o vers=3,mountvers=3,proto=tcp,mountproto=tcp,port=21349,mountport=21349,nolock,nosuid,nodev 127.0.0.1:/ "$HOME/Harborleaf/work"
ls "$HOME/Harborleaf/work"
```

用 `harborleaf pin "$profile" reports` 下载并保留卷内的 reports 目录。用 `status` 核对下载完成，再离线使用。`pause` 和 `resume` 暂停和恢复同步。恢复后检查上传队列、错误、冲突及远端文件。删除会同步到远端。

使用完毕后退出正在访问该目录的程序，确认待上传内容已处理，运行 `sudo umount "$HOME/Harborleaf/work"`，再到服务终端按 Ctrl-C。配置文件应保持 0600；其中的密码混淆可逆。缓存和待上传日志在 `${XDG_DATA_HOME:-$HOME/.local/share}/harborleaf/<volumeID>`。备份时先卸载并停止服务，同时保存配置与数据目录。修改已有配置的服务器或根目录会触发身份保护；要连接另一个目录，请创建新配置。

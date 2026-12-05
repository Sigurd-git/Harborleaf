# Harborleaf command-line client for Linux

[简体中文](linux.md) · [Linux desktop guide](linux-gui.en.md) · [macOS user guide](https://github.com/Sigurd-git/Harborleaf/blob/main/docs/guide.en.md)

Harborleaf runs in the foreground and serves one connection over local NFSv3. Use a personal computer or isolated VM. Other local users who can reach the NFS port can request files. The management token protects only the control interface.

## Install

Download the x86_64 Linux archive and matching `SHA256SUMS.txt` from [GitHub Releases](https://github.com/Sigurd-git/Harborleaf/releases). The package is built and tested on Ubuntu 24.04. Install the system NFS client, such as `nfs-common` on Debian or Ubuntu or `nfs-utils` on Fedora. Set `package` to the name of the downloaded archive without the suffix:

```sh
package=Harborleaf-0.2.22-linux-x86_64
grep -F "  $package.tar.gz" SHA256SUMS.txt | sha256sum --check &&
  tar -xzf "$package.tar.gz" &&
  install -Dm755 "$package/harborleaf" "$HOME/.local/bin/harborleaf"
export PATH="$HOME/.local/bin:$PATH"
```

To build from source, install the Go toolchain in `release.json`, a C compiler, Python 3.11 or later, and the Linux NFS client. Run `bash scripts/build-linux.sh`, then install `dist/linux/harborleaf` in your path.

## Configure and mount

Use your own server address and account. The command prompts for the password when you specify `--password`.

```sh
mkdir -p -m 700 "$HOME/.config/harborleaf"
profile="$HOME/.config/harborleaf/work.json"
harborleaf init --type webdav --user demo --password "$profile" https://dav.example.org/files/
harborleaf serve "$profile"
```

For SFTP, verify the server’s public key through a trusted channel and add it to `known_hosts`. Load your key into `ssh-agent` or use `--password`. For FTP use `--type ftp`, or `--type ftps` for explicit TLS. Use distinct NFS and control ports for concurrent connections.

In another terminal, check that `status` reports `initialized: true`, then mount to an empty folder. These commands use the default NFS port.

```sh
profile="$HOME/.config/harborleaf/work.json"
harborleaf status "$profile"
mkdir -p "$HOME/Harborleaf/work"
sudo mount -t nfs -o vers=3,mountvers=3,proto=tcp,mountproto=tcp,port=21349,mountport=21349,nolock,nosuid,nodev 127.0.0.1:/ "$HOME/Harborleaf/work"
```

Use `harborleaf pin "$profile" reports` to keep the `reports` directory offline. Check the status before accessing files offline. Use `pause` and `resume` to control sync. Check pending uploads and conflicts after reconnecting. Deletions propagate to the server.

To stop, close apps using the mount and check pending uploads. Run `sudo umount "$HOME/Harborleaf/work"`, then press Ctrl-C in the service terminal. Keep the config permissions at 0600. Back up the config and `${XDG_DATA_HOME:-$HOME/.local/share}/harborleaf/<volumeID>` after unmounting and stopping the service. Create a separate configuration for a different server or folder.

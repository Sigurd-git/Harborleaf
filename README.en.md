# Harborleaf

[简体中文](README.md)

Harborleaf opens WebDAV, FTP, FTPS, and SFTP folders in Finder. Use an SFTP alias from your Mac’s existing SSH configuration and keep the files you need offline. When both sides change a text file, you can ask Claude or ChatGPT to draft a merge and review it before saving.

## Get started

- Download the Apple Silicon macOS package or the x86_64 Linux archive from [GitHub Releases](https://github.com/Sigurd-git/Harborleaf/releases). macOS preview packages use ad hoc signing and are distributed without Apple notarization.
- Open Harborleaf and choose **Settings → 通用 (General) → 语言 (Language) → English**. The setting also applies to Harborleaf’s Finder badges and context menu.
- Follow the [macOS user guide](docs/guide.en.md) to connect, keep files offline, and resolve a conflict. See [troubleshooting](docs/troubleshooting.en.md) if a connection or transfer needs attention.
- On Linux, use the [desktop guide](docs/linux-gui.en.md) or the [command-line guide](docs/linux.en.md). The GTK app reuses your OpenSSH aliases and can draft a merge for review when text files conflict.

## What Harborleaf does

- **Reuses OpenSSH.** Select **This Mac’s Existing SSH Settings** when adding SFTP. Enter the alias that already works in Terminal. Harborleaf uses the account, keys, jump hosts, and trust settings from your SSH configuration and can reuse an existing SSH master connection.
- **Keeps selected files available offline.** In Finder, choose **Download to This Mac for Offline Use**. After downloads finish, you can open and save those files offline. Pending changes upload automatically when you reconnect.
- **Keeps both versions of conflicting files.** The server version stays at the original path and your version is saved beside it. Optional AI assistance compares the versions or drafts a text merge. You review and approve changes before Harborleaf saves them.
- **Shows sync state in Finder.** The extension adds badges and actions for offline copies, freeing space, syncing, and permanent deletion.

To build from source, follow the [macOS build instructions](docs/guide.en.md#build-from-source). Harborleaf’s own code is licensed under [MIT](LICENSE). See the [changelog](CHANGELOG.md) for release history.

# Harborleaf

[**Official website ↗**](https://harborleaf.foamy-spice-3305.chatgpt.site/en/) · [Download 0.2.47](https://github.com/Sigurd-git/Harborleaf/releases/tag/v0.2.47) · [User guide](docs/guide.en.md)

<a href="README.zh-CN.md"><img src="https://raw.githubusercontent.com/Sigurd-git/Harborleaf/main/docs/media/en/language.png" alt="Simplified Chinese" width="150"></a>

Harborleaf opens remote WebDAV, FTP, FTPS, and SFTP folders in Finder on macOS and in your file manager on Linux. The Windows x64 app opens them as drives in File Explorer. Download the files you need before you leave, then open, edit, and save them offline. Harborleaf uploads your changes when the server is reachable again.

Wait for files to finish downloading before going offline. If the server address differs from the one used last time, Harborleaf pauses sync. You can still open downloaded files. To save back to their original location, verify the server and resume syncing.

![A lighthouse on a rocky coast at dusk. Remote folders, at home in Finder.](https://raw.githubusercontent.com/Sigurd-git/Harborleaf/main/docs/media/en/hero.png)

The macOS app includes a Swift desktop interface and a Finder extension. Linux has a GTK desktop app and a command-line client. The Windows desktop app uses WinFsp. All three use the same Go offline engine. Choose the guide for your setup. [macOS](docs/guide.en.md) · [Linux desktop](docs/linux-gui.en.md) · [Linux command line](docs/linux.en.md) · [Windows x64](docs/windows.en.md)

## macOS product demo

[![Play the English film. The preview shows connection settings, Finder, offline edits, uploads, and merge review.](https://raw.githubusercontent.com/Sigurd-git/Harborleaf/main/docs/media/en/harborleaf-demo.gif)](https://harborleaf.foamy-spice-3305.chatgpt.site/en/?film=en)

[**Play the English macOS film with sound (42 seconds, 4K)**](https://harborleaf.foamy-spice-3305.chatgpt.site/en/?film=en) · [Download MP4](https://raw.githubusercontent.com/Sigurd-git/Harborleaf/main/docs/media/en/harborleaf-demo.mp4) · [Download English captions](https://raw.githubusercontent.com/Sigurd-git/Harborleaf/main/docs/media/en/harborleaf-demo.vtt)

Follow the macOS workflow from connection settings and the Finder menu through offline editing, upload and merge review. The app screens come from the English macOS build. The Finder context menu is illustrated with its English commands. The 120 BPM electronic arrangement of *Tide Canon* plays the original motif on synths over syncopated bass and light drums. The composition and recording are available under CC0. [Listen to the arrangement](docs/media/tide-canon.m4a) · [Original two-part score (PDF)](docs/media/tide-canon.pdf) · [Music source and license](scripts/demo/MUSIC.md)

### Reuse your SSH configuration

Create an SFTP connection, choose the option to use this computer’s SSH settings, and enter an alias that already works in your terminal, such as `team-server`. Harborleaf reuses your account, keys, jump hosts, and active SSH master connection.

![The macOS connection editor uses the existing SSH alias team-server for an SFTP folder.](https://raw.githubusercontent.com/Sigurd-git/Harborleaf/main/docs/media/en/connection.png)

### Take a folder with you in Finder

The menu and badges shown below require an authorized Finder extension. The 0.2.47 preview disables both. You can still browse mounted folders in Finder and check sync status in Harborleaf.

![An illustration of the macOS Finder menu highlights Download to This Mac for Offline Use.](https://raw.githubusercontent.com/Sigurd-git/Harborleaf/main/docs/media/en/finder.png)

### Keep editing offline

Open, edit, and save downloaded files as usual. Your changes stay on the computer, and the transfer queue shows which files are waiting. Harborleaf uploads them automatically when the connection returns.

![The macOS connection detail shows files waiting to upload while the server is offline.](https://raw.githubusercontent.com/Sigurd-git/Harborleaf/main/docs/media/en/offline.png)

### Review both versions before merging

Harborleaf keeps both the server and local versions. If you want help, enable **AI Conflict Suggestions** (off by default) and use your signed-in Claude or ChatGPT account to draft a text merge. In the example, the draft keeps the local delivery details and the next steps added on the server. Review the draft before accepting it. The original local version remains as a separate copy after saving.

![The macOS merge preview shows the delivery details and next steps in the combined handoff draft.](https://raw.githubusercontent.com/Sigurd-git/Harborleaf/main/docs/media/en/conflict.png)

## Current release

| Item | Status |
| --- | --- |
| Version | [0.2.47 prerelease, build 53](https://github.com/Sigurd-git/Harborleaf/releases/tag/v0.2.47) |
| Architecture | The macOS release targets Apple Silicon (arm64). The Linux desktop and command-line clients are built and tested on x86_64. The Windows desktop app targets x86-64 (AMD64). |
| Operating system | The macOS binary targets macOS 14.0. GitHub Actions verifies candidate packages on Apple Silicon running macOS 15. |
| Downloads | macOS packages, the Linux desktop and CLI archive, the Windows portable ZIP, and SHA-256 checksums are available from [GitHub Releases](https://github.com/Sigurd-git/Harborleaf/releases). |
| Signing | Local macOS builds and preview packages use ad hoc signing and ship without Apple notarization. |

See the changelog for changes, tested environments, and known limitations in each release. [Changelog](CHANGELOG.md)

## Get started

Choose English, Simplified Chinese, or the system language in **Settings → General → Language**. The macOS guide walks through installation, connecting, checking that downloads are complete, pausing sync to edit, and verifying the server copy after resuming. [User guide](docs/guide.en.md)

| What you want to do | Where to go |
| --- | --- |
| Download a package | [Current release for macOS, Linux and Windows](https://github.com/Sigurd-git/Harborleaf/releases/tag/v0.2.47) |
| Install a downloaded package | [macOS installation](docs/guide.en.md#install) · [Linux installation](docs/linux-gui.en.md#install) · [Windows installation](docs/windows.en.md#install) |
| Build and install from source | [Build macOS](docs/guide.en.md#build-from-source) · [Build Windows](docs/windows.en.md#settings-and-source-builds) |
| Update an existing installation | [Update and back up](docs/guide.en.md#update-and-back-up) |
| Act on a message in the app | [Troubleshooting](docs/troubleshooting.en.md) |

## Main features

- **Connect to WebDAV, FTP, FTPS, or SFTP.** SFTP can use the aliases, keys, jump hosts, and active SSH master connections from your local `~/.ssh/config`.
- **Work offline.** Check that your files are fully downloaded before going offline. Once downloads finish, you can open, edit, create, rename, and delete items offline. Changes stay on the Mac until they upload automatically.
- **Keep both sides of a conflict.** The server version stays at the original path. Harborleaf saves the local edit beside it as a named conflict copy so you can choose which to keep. An optional setting can resolve byte-identical duplicates. When enabled, Harborleaf keeps a copy in the Mac’s Trash before removing the redundant copy from the folder and server. This setting is off by default.
- **Finder integration.** Authorized builds provide context menus and file status badges.
- **Permanent deletion.** Deleting an item is permanent. Harborleaf does not provide a recycle bin.

On macOS, **Find WeChat Files** filters by filename, path, modification date and missing local copies. Each computer can use one WeChat backup destination. Choose **Recover Gallery Entries** to see attachments from other computers sharing the same archive.

Back up WeChat and WhatsApp attachments and Codex and Claude Code sessions over WebDAV, FTP, FTPS, or SFTP. Search the gallery and preview verified files while a backup runs. On macOS, you can schedule backups and restore files to their original locations. [Attachment Archive guide](docs/attachment-archive.md)

## Build the macOS app from source

Install Xcode with Swift 6, Go with CGO and SQLite support, and uv. The Go toolchain version is pinned in `release.json`. The build and test scripts use Python. The macOS app runs independently of Python. [Install uv](https://docs.astral.sh/uv/)

```sh
uv sync --locked
bash scripts/build-app.sh
```

The build writes `dist/Harborleaf.app` and `dist/build-manifest.json`. Set `HARBORLEAF_OUTPUT_DIR` to choose another output directory. [Install a source build](docs/guide.en.md#build-from-source)

Maintainers can find the DMG and ZIP packaging, signing, notarization, and release verification steps in the [release guide](https://github.com/Sigurd-git/Harborleaf/blob/main/docs/release.md).

## Documentation

The `Documentation` folder in the macOS package includes the English and Chinese user guides, troubleshooting guides, changelog, and READMEs. The technical index and third-party license inventory are available in the repository.

| Document | Contents |
| --- | --- |
| [macOS user guide](docs/guide.en.md) | Installation, connections, offline use, updates, data locations, and backups |
| [Linux desktop guide](docs/linux-gui.en.md) · [CLI guide](docs/linux.en.md) | Installation, mounting, SSH settings, offline work, and text merges |
| [Windows x64 guide](docs/windows.en.md) | Installation, drive letters, offline work, and conflict review |
| [Troubleshooting](docs/troubleshooting.en.md) | Match the message on screen to its cause, locate your files, and find the next action |
| [Changelog](CHANGELOG.md) | Release changes, tested environments, and known limitations |
| This README | Release status and starting points |
| [Technical index](https://github.com/Sigurd-git/Harborleaf/blob/main/docs/technical-index.md) | Implementation overview, protocol and service contracts, verification records, and test commands |
| [Third-party licenses](https://github.com/Sigurd-git/Harborleaf/blob/main/docs/third-party-licenses.md) | License texts also ship in `Harborleaf.app/Contents/Resources/ThirdPartyLicenses` |

## Star history

![Cumulative GitHub stars for Harborleaf by date](https://raw.githubusercontent.com/Sigurd-git/Harborleaf/main/docs/star-history.svg)

The chart groups current stars by the dates they were added. It refreshes after new stars and checks daily for removals.

## Contributing and license

The contribution guide covers the project layout and platform test commands. Use the security policy to report a vulnerability privately. Harborleaf’s own code uses the MIT License. Third-party code follows its accompanying licenses. [Contributing](https://github.com/Sigurd-git/Harborleaf/blob/main/CONTRIBUTING.md) · [Security policy](https://github.com/Sigurd-git/Harborleaf/blob/main/SECURITY.md) · [MIT License](LICENSE)

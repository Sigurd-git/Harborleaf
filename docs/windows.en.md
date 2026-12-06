# Harborleaf for Windows x64

The desktop app targets 64-bit Windows on Intel and AMD processors (x86-64). It mounts a server folder as a drive in File Explorer using WinFsp and the same offline engine as the macOS and Linux apps.

## Install

1. Install the **WinFsp 2.1** Core feature. The driver must match your Windows system architecture. Use an administrator account to install the driver, then run Harborleaf under your regular account. [WinFsp download](https://github.com/winfsp/winfsp/releases/tag/v2.1)
2. Check that **Microsoft Edge WebView2 Runtime** is installed. Choose the x64 installer. [WebView2 download](https://developer.microsoft.com/microsoft-edge/webview2/#download)
3. Extract `Harborleaf-<version>-windows-x86_64.zip` and open `Harborleaf.exe` from the extracted folder. Keep the supplied `WebView2Loader.dll` beside it. The candidate is a portable ZIP with an unsigned Windows executable. [GitHub Releases](https://github.com/Sigurd-git/Harborleaf/releases)

## Connect to a server

Select **New connection** in the sidebar. Choose WebDAV, FTP, FTPS or SFTP and enter your server, folder and account. Use a full service URL for WebDAV. For FTP, FTPS and SFTP, supply a hostname and a separate port if you use a nondefault one. FTPS uses explicit TLS.

SFTP supports password or private-key authentication. For a private key, enter its absolute path under **Advanced options** and use the password field for the key passphrase. Harborleaf verifies the host against `%USERPROFILE%\.ssh\known_hosts`. Use Windows OpenSSH to connect and verify the fingerprint before adding a host key. Windows uses explicit server settings.

Test and save the connection, choose **Connect**, then **Open in File Explorer**. Harborleaf can choose a free drive letter automatically. You can also select D through Z in Advanced options. The drive is available to the user running Harborleaf.

## Work offline and sync

Under **Files available offline**, choose **Download for offline use** and enter a path relative to the drive, such as `notes\methods.md`. Leave it blank to keep the entire drive offline. Wait for the selection to finish downloading before working without a connection. Open and save downloaded files through the drive as usual. When the server is reachable again, Harborleaf uploads the queued changes. Use **Pause sync** and **Resume sync** to control uploads.

When both sides edit a file, the connection panel shows the conflict. Keep both versions or confirm that the local version should replace the file at the original path. For static PNG and JPEG files, open the image comparison from the conflict card. Inspect the side-by-side previews, overlay or pixel difference view and the separate modification, capture and creation times. You can confirm sending metadata-stripped previews and comparison facts to the selected AI tool, or close the review to decide later. In Settings, choose the provider and check the CLI path. Select a model reported by the CLI, refresh the list, or type an ID. For two UTF-8 text files, choose **Review and merge text** to edit a draft or ask the selected model to advise or draft a merge. For long files, page through the text to review or edit it. AI processes the differences in sections, and saving writes the complete draft. Harborleaf checks the original versions again before saving and keeps the separate local conflict copy.

File Explorer displays names that Windows can represent. Deletions sync to the server. Save and close open files before disconnecting. Back up `%LOCALAPPDATA%\Harborleaf` to preserve queued changes when moving devices. Credentials use Windows DPAPI for the current Windows user. Re-enter passwords on a new computer.

## Settings and source builds

Choose English, Simplified Chinese or the system language in **Settings**. Light and dark appearances follow Windows.

On Linux, install Python 3.11 or newer, `x86_64-w64-mingw32-gcc` and the Go toolchain in `release.json`. Run `bash scripts/build-windows.sh` to produce the ZIP in `dist/windows`. Set `HARBORLEAF_OUTPUT_DIR` to select another directory or `HARBORLEAF_WINDOWS_CC` to use another compatible Windows x64 C compiler.

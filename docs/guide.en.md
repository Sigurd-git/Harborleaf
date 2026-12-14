# Harborleaf for macOS

[简体中文](guide.md) · [Troubleshooting](troubleshooting.en.md) · [Linux](linux.en.md)

Harborleaf opens a server folder in Finder. After downloading selected items for offline use, you can edit and save them normally. Harborleaf uploads pending changes when it can reach the server again.

## Install

1. Download the macOS DMG or ZIP and `SHA256SUMS.txt` from the same [release](https://github.com/Sigurd-git/Harborleaf/releases). These preview packages target Apple Silicon and use ad hoc signing. macOS may block an unnotarized package downloaded on a different Mac.
2. In Terminal, run `shasum -a 256 -c SHA256SUMS.txt` from the downloads folder. If the release includes both platforms, you can check the line for the archive you downloaded with `grep -F 'your-archive-name' SHA256SUMS.txt | shasum -a 256 -c -`. Open the archive after its checksum matches.
3. Drag Harborleaf.app to Applications and open it. The minimum deployment target is macOS 14. Check the release notes for the versions actually tested.
4. For English, choose **Harborleaf → Settings → 通用 (General) → 语言 (Language) → English**. You can also choose **System Language** or **简体中文**.

### Build from source

Use Xcode with Swift 6, the Go version recorded in `release.json`, and uv. From the repository root, run:

```sh
uv sync --locked
bash scripts/build-app.sh --install
```

Omit `--install` to build the app without installing it. Find the app and build manifest in `dist/`.

## Enable the Finder extension

Development builds made with ad hoc signing leave Harborleaf badges and context menus off. Mounting, opening mounted folders in Finder, and syncing still work.

In **Settings → General**, check **Finder Badges and Context Menu**. Choose **Manage Extensions** or open macOS **System Settings → General → Login Items & Extensions → Finder Extensions** and enable Harborleaf. Finder badges and context menu commands use the language you select in Harborleaf.

## Add and connect to a server

1. Choose **New Connection** and give the connection a name.
2. Select **WebDAV**, **FTP**, or **SFTP**. For WebDAV, include the service root in the address, for example `https://example.com/dav/`. For FTP, enable **Encrypt Transfers (FTPS)** when supported.
3. For SFTP, choose a sign-in method:
   - **This Mac’s Existing SSH Settings.** Enter the same alias or host that works in `ssh my-server` in Terminal. Harborleaf uses the account, port, keys, jump host, and host verification configured for that alias. Unlock passphrase-protected keys in Terminal or load them in your SSH agent before connecting. Harborleaf can reuse a running SSH master connection and leaves it running when you disconnect.
   - **Username and Password or Key File.** Enter the server address and username, then a password or key file. Use **Verify Server Identity** to compare the fingerprint with one you obtained through a trusted channel.
4. Enter **Folder on the Server** if you want a specific folder. Under advanced options, you can change the name or local location in Finder. The default is below `~/Harborleaf`.
5. Choose **Test Connection**, then **Save Connection**. Choose **Connect**, followed by **Open in Finder**. Testing reads the server folder without uploading files.

## Keep files offline and sync changes

1. In Finder, right-click a file or folder and choose **Download to This Mac for Offline Use**.
2. Wait for a green badge and check **Files Available Offline** in Harborleaf. A cloud badge means content still needs to be downloaded. Keeping a folder offline includes all of its contents and new files added to it later.
3. Open, edit, and save downloaded files as usual. Pending uploads stay on this Mac and are sent when you reconnect. Use **Pause Sync** and **Resume Sync** if you want to try the workflow while staying connected to the network.
4. After uploading finishes, check the changed file on the server. If it was also edited there, Harborleaf keeps both versions.

Use **Stop Keeping on This Mac** if a file no longer needs to stay offline. Use **Free Up Space on This Mac** to remove local copies that can be downloaded again. Pending uploads, conflicts, and open files are protected. **Delete Permanently** deletes the server item, so use it only when you want to remove the file itself.

## Resolve conflicts with optional AI assistance

Harborleaf keeps the server version at its original path and saves this Mac’s version beside it as a conflict copy. You can use either version or keep both.

For a static PNG or JPEG, choose **Compare images and choose…** on the conflict card. View the two images side by side, overlay them or highlight changed pixels. Capture, generation and file modification times are shown with their sources when available. You can choose a version yourself or ask your selected model to explain the differences.

To ask AI for suggestions, open **Settings → File Conflicts**, enable **AI Conflict Suggestions**, and select Claude or ChatGPT and its model. Harborleaf uses the installed CLI and its own sign-in. For Codex, sign in with ChatGPT or an API key. For Claude, enter an API key. Refresh the account’s models in Settings and select a model from the list. You can disable automatic suggestions and ask individually instead.

For two available UTF-8 text versions, choose **Ask Claude to Merge Both Versions…** or the equivalent for ChatGPT. Review the merged draft and any lines Harborleaf reports as missing. Choose **Use Merged Content…** and confirm only after checking it. Harborleaf verifies that neither version has changed since the draft. The original Mac version stays beside the file as a copy.

## Update and back up

Wait for uploads or save pending changes to a separate local folder, disconnect, and quit before replacing the app. You can keep the previous application as a backup. Current Harborleaf versions reopen your connections and local data. When migrating from the app’s old name, record your settings, back up data, and create new Harborleaf connections. [中文迁移说明](guide.md#update)

If you used attachment or session backups, keep the old files and manifests. See [Existing attachment and session backups](attachment-archive.md) before migrating those records.

Back up settings and data only after disconnecting and quitting. The app’s data is under `~/Library/Application Support/Harborleaf`. Keep connection files, offline data and pending uploads together. If sync is paused because a server identity changed, verify the target before resuming. [Troubleshooting](troubleshooting.en.md#sync-is-paused)

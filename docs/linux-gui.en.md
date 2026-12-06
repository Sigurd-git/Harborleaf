# Harborleaf for Linux

[简体中文](linux-gui.md)

Harborleaf mounts your server files in your Linux file manager. The desktop app manages connections, offline downloads, uploads, and conflicts. The same archive includes the [command-line client](linux.en.md).

## Install

Download the Linux x86_64 archive and `SHA256SUMS.txt` from GitHub Releases. Check the archive before extracting it. On Debian or Ubuntu, install GTK 3, the NFS client, OpenSSH, and the PolicyKit launcher.

```sh
sha256sum --ignore-missing --check SHA256SUMS.txt
tar -xzf Harborleaf-0.2.22-linux-x86_64.tar.gz
cd Harborleaf-0.2.22-linux-x86_64
sudo apt install python3-gi gir1.2-gtk-3.0 nfs-common openssh-client pkexec
./harborleaf-gui
```

From your desktop session, run `./install-desktop.sh` to add Harborleaf to your application menu. Keep the extracted directory in place. Your desktop needs a running PolicyKit authentication agent. Harborleaf starts its sync service as your user and asks for administrator authorization when mounting or unmounting. Use Harborleaf on a personal computer or isolated VM. Other local users who can reach the NFS port can request mounted files.

## Reuse your SSH settings

Open **New Connection**, select **SFTP**, and leave **Use This Computer’s SSH Settings** checked. Enter the alias you already use with `ssh` and the remote folder. Harborleaf uses OpenSSH to read your existing SSH config and reuse keys, jump hosts, and active master connections. You can also select a different OpenSSH config file.

Host keys must already be trusted. Verify a new host key in a terminal first. If your key requires a passphrase, unlock it through your SSH agent before connecting. Harborleaf uses non-interactive SSH. Click **Test Connection**, then **Save Connection** and **Connect**. WebDAV, FTP, and FTPS are also available.

## Work offline

In **Files**, right-click an item and choose **Download for Offline Use**, or choose **Keep This Folder Offline**. Wait for the status to show that the item is downloaded. Open files from Harborleaf or your file manager. Edits to downloaded files can be queued while the server is offline. Use **Transfers** to pause, resume, retry, or export pending changes. Disconnect from Harborleaf when you want to unmount cleanly. Closing only the window keeps mounted connections running.

## Compare image conflicts

In **Conflicts**, choose **Compare Images…** for static PNG and JPEG files. Zoom both previews together, or compare equal-sized versions using the overlay and pixel difference views. Modification, capture and creation times are listed separately. **Decide Later** leaves the conflict open. Asking AI requires confirmation to send the two metadata-stripped previews, dimensions, pixel differences and available times. Choosing a version checks both original files again.

## Review a conflict with AI

In **Settings**, enable **AI Conflict Suggestions** and select Claude or ChatGPT / Codex. Install and sign in to the corresponding CLI in a terminal. Settings shows its executable path. Choose a model reported by the CLI, refresh the list, or enter an ID manually. In **Conflicts**, select **Ask AI** for a recommendation or **Draft a Merge** for a proposed file. Harborleaf asks before sending text for review. It processes the differences in long inputs in sections and offers a draft after all sections succeed. Review the draft and compare both originals before confirming. Harborleaf checks that both versions still match the reviewed content and preserves the previous local version as a separate file.

**Settings → Language** offers System Language, English, and Simplified Chinese.

# Harborleaf troubleshooting

[User guide](https://github.com/Sigurd-git/Harborleaf/blob/main/docs/guide.en.md) · [简体中文](troubleshooting.md)

## Connection fails

- Check the protocol, address, port, and server folder. For WebDAV, the URL must include the service root. For FTP or SFTP, use the separate folder field.
- For SFTP with this Mac’s SSH settings, run `ssh your-alias` in Terminal first. Complete any host verification and unlock the keys there. Harborleaf uses OpenSSH in the background without an interactive password prompt.
- Choose **Edit Connection → Test Connection**. If that succeeds but the folder still does not appear, check whether the Finder location is already in use. Use **Connection Details → View Log** for more information.

## Finder commands or badges are missing

In **Settings → General**, check **Finder Badges and Context Menu** and enable Harborleaf in macOS Finder Extensions. Open a mounted Harborleaf folder and right-click an item in it. Another extension may take precedence for badges. Harborleaf still includes status at the top of its context menu.

## A download or upload is stalled

- A file must be fully downloaded before you can open it offline. See **Files Available Offline → Show Incomplete Downloads**. Wait for downloads to finish before relying on them offline.
- If the Mac is low on space, choose **Free Up Space on This Mac** for copies you can download again. Pending uploads and conflicts are kept.
- If you see **Last Save Incomplete**, save a separate copy from your editing app to a regular local folder. Check Harborleaf’s status before assuming the edits were uploaded.
- Reconnect and check **Transfers** for details. If a file changed on both sides, compare the versions before choosing what to keep.

## Sync is paused

When SSH resolves to a different server or settings change, Harborleaf pauses writes to avoid sending changes to the wrong place. Existing downloaded files can still be opened.

Open the connection and choose **See How to Resume**. Restore the original SSH or server settings if they changed by mistake. If your SSH alias now uses a different node for the same shared folder, confirm the account and directory and use **Verify Files and Resume Sync** when available. If the new destination is a different folder, save pending changes to this Mac and create a new connection for it.

## AI advice or merge is unavailable

Enable **AI Conflict Suggestions** and check the sign-in status in **Settings → File Conflicts**. Install the matching CLI, then sign in inside Harborleaf. Codex supports ChatGPT or an OpenAI API key; Claude Code requires an Anthropic API key. Refresh the account’s model list and choose an entry. Claude and Codex remember separate selections for advice and merges. A text merge reads two complete UTF-8 versions. Long inputs are processed in sections, with shared content retained locally. If Harborleaf reports missing lines, review them before saving. If a source version changes while you’re reviewing, request a new draft.

For static PNG and JPEG conflicts, choose **Compare images and choose…** to view the versions side by side, overlay them or highlight changed pixels. Capture, creation and file modification times are identified separately. The comparison works with AI off. Asking AI sends two metadata-stripped previews and the displayed measurements and times after a separate confirmation. Close the comparison to leave the choice open.

When a connection has two or more conflicts, **Resolve These Conflicts Together** appears above the conflict cards. You can keep or delete all files you deleted that are still on the server, use the server version or this Mac’s version for all files changed in both places, or review and apply AI suggestions. Each button opens a list of every file and what would happen to it. Deselect any file before confirming; suggestions that delete or replace a server file, and suggestions the AI was unsure about, start out deselected. Files that changed after the list opened are skipped and reported. Asking AI about several files sends only the beginning of a large text file.

## A folder will not disconnect

Save and close files in the folder. Leave it in Terminal with `cd ~` and stop any active transfers before retrying. Harborleaf keeps pending changes that it has already saved locally. Unsaved edits in other apps still need to be saved in those apps.

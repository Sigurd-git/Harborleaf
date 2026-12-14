# Harborleaf troubleshooting

[User guide](https://github.com/Sigurd-git/Harborleaf/blob/main/docs/guide.en.md) · [简体中文](troubleshooting.md)

## Connection fails

- Check the protocol, address, port, and server folder. For WebDAV, the URL must include the service root. For FTP or SFTP, use the separate folder field.
- For SFTP with this Mac’s SSH settings, run `ssh your-alias` in Terminal first. Complete any host verification and unlock the keys there. Harborleaf uses OpenSSH in the background without an interactive password prompt.
- Choose **Edit Connection → Test Connection**. If that succeeds but the folder still does not appear, check whether the Finder location is already in use. Use **Connection Details → View Log** for more information.

## Finder commands or badges are missing

Starting in 0.2.46, ad hoc signed development and local builds do not access the Finder extension's shared container. These builds have no Harborleaf badges or context menu, but you can still open mounted folders in Finder and sync files.

In a distribution build authorized to use the App Group, denying shared container access pauses the integration. To retry, use **Settings → General → Finder Badges and Context Menu** in Harborleaf. If the Finder extension was also denied, choose **Retry Finder Integration** in the Harborleaf menu in the Finder toolbar. You may need to add the button to the toolbar first.

In **Settings → General**, check **Finder Badges and Context Menu** and enable Harborleaf in macOS Finder Extensions. Open a mounted Harborleaf folder and right-click an item in it. Another extension may take precedence for badges. Harborleaf still includes status at the top of its context menu.

## Storage on this Mac looks larger than expected

Select a connected volume and choose **On This Mac → Manage Storage…**. You can also open it from **Connection** or **Settings → General**. Settings uses the connection selected in the main window. Check the name at the top and select a category in the chart for details.

**Space Used on This Mac** includes local copies, upload snapshots, file lists, sync records and database logs. Listing a remote file uses a small amount of space for its metadata. Opening, previewing or uploading a file may leave a local copy. Folders kept offline also download new files automatically, respecting any exclusions.

- **Reclaim Space** removes safe remnants of deleted files and reclaims unused database pages. Automatic maintenance also runs in batches below the cache limit. The first cleanup of an older database needs temporary space and may wait for sync to finish. Follow the message, refresh usage and try again.
- **Clear Regular Cache** asks for confirmation before removing copies you can download again. You’ll need an internet connection the next time you open those files.

Both actions preserve server files, offline rules and exclusions, open files, pending edits, conflicts and recovery data. Upload snapshots can outlast their original tasks. The estimate is checked again at cleanup time. The reported change in this connection’s usage may differ from the change in free space macOS reports for the entire disk.

If the running service does not support storage management, wait for sync to finish, safely disconnect the volume and reconnect with the updated app. Leave the connection and database files in place.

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

## A deleted folder keeps coming back as a conflict

The conflict card shows a folder and says that the folder on the server holds content this Mac has not seen. Harborleaf never deletes content it has not seen, so asking again cannot work. Choose **Review What Is Left and Delete…** instead. Opening the list only reads the server.

The list shows everything the server holds in that folder now, with sizes and dates. Ticked items will be deleted; everything starts ticked. Untick what you want to keep. Keeping a file also keeps the folders above it. The bottom line states how many items and how much data will go, and whether the folder itself is deleted. Confirm with **Delete These … Items and the Folder**. Harborleaf cannot bring them back.

Items with unsynced changes on this Mac are kept this time. If the server's content changes between looking and confirming, nothing is deleted and the list is shown again. When a folder holds too much to list, only the listed part can be deleted; settle its subfolders first or delete it on the server. To keep everything, choose **Keep the Folder on the Server**.

The Linux and Windows apps do not have this list yet. Deleting a folder that still holds content is refused there with a message; use the macOS app or delete it on the server.

## Troubleshooting Assistant

Use the assistant when nothing above fits or an item stays stuck. Open it from the sidebar, the bottom of a connection page, a connection's menu, the Help menu, or the bottom of the conflicts window. It uses the AI chosen in **Settings → File Conflicts**, which must be switched on and signed in.

Describe the problem, choose a connection and select **Analyze**. The AI returns an assessment and several options, safest first. Each option states whether it only looks or changes this Mac or the server, and whether it can be undone. Run steps one at a time, then choose **Continue with These Results** if the problem remains. A conversation has at most six rounds.

**What is sent:** your description and a state summary with connection names, addresses, folders, counts, the paths of files with problems, and error messages; the end of the log when ticked. Anything that looks like a password, token or key is removed, and the home folder is written as `~`. File contents are never sent. Command output is sent only when you tick it.

**What the AI can do:** it only proposes. Every step waits for your click and is one of three kinds.

| Step | Notes |
| --- | --- |
| A Harborleaf action | Refresh the file list, retry uploads, pause or resume sync, connect, disconnect, open the conflicts page, review what is left in a folder, open the log, open Help. The line starting “What Harborleaf will do” is written by Harborleaf |
| A command | Shown exactly as it would run. Harborleaf judges the risk; see below |
| For you to do | Something on the server or in another app. Choose **I Have Done This** afterwards |

Harborleaf classifies each command from the command itself. The AI's description plays no part.

| Label | Commands | How it runs |
| --- | --- | --- |
| Only reads | Every part only looks and nothing is written to a file, for example `ls`, `stat`, `find`, `du`, `df`, `ps`, `head`, `tail`, `grep`, `mount`, `ping -c`, `dig`, `log show`, `diskutil list` | **Approve and Run** |
| May change something | Any other command Harborleaf can read, such as deleting or moving a file, ending a process, `ssh` to a server, or running a script | **Run Anyway…**, then **Run** in a dialog that lists the reasons |
| Not run | Needs administrator rights (`sudo`); reads the keychain, private keys or tokens; touches Harborleaf's sync database or data files other than logs; could erase a disk, the home folder or a whole connection folder; runs downloaded content as a script; uses variables, command substitution or brace expansion | **Copy Command** only. You decide in Terminal |

Commands run in an empty temporary folder for at most 60 seconds. Harborleaf never runs a command as an administrator and cannot undo what a command did. Deletions and moves inside a connection folder are synced to the server, and the confirmation dialog says so.

Each question, approved action and command is recorded in `~/Library/Application Support/Harborleaf/Assistant/audit.log` with its time and exit code, without output.

The Linux and Windows apps do not have the assistant yet.

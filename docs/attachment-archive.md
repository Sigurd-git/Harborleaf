# 附件归档 / Attachment Archive

## macOS

在 macOS 的 Harborleaf 中选中可写的 WebDAV、FTP、FTPS 或 SFTP 连接，在详情页找到「附件归档」。归档设置按连接保存，开启后可直接运行，无需先挂载到 Finder。对公网服务使用 HTTPS、FTPS 或 SFTP。明文 HTTP 和 FTP 仅允许回环和受支持的私网数字地址。

1. 选择归档目录、来源应用、类型、文件年龄和大小。要归档较小的 WhatsApp 视频，可将最小体积设为 `0 MiB` 并选中视频。微信和 WhatsApp 仅扫描已知的原件目录，消息数据库、聊天记录和缩略图留在本机。选择 Codex 或 Claude Code 后，可以备份符合规则的会话原件和可识别资源，并按标题、项目、时间和会话 ID 搜索。
2. 「预览候选」只扫描这台 Mac，列出符合规则的文件和预计可释放空间，不上传或删除。要上传，请点「立即备份」或开启定时增量备份。进度条显示当前文件的上传或回读核验字节数。定时任务仅在 Harborleaf 运行时执行，重开时按上次尝试时间检查。
3. 打开归档图库后，可以在备份时预览已经核验的条目。每个文件归档成功后就会显示。连接页的文件合计体积按图库里的记录加总。可见的照片、视频和 PDF 优先用已校验的本机副本生成缩略图。Harborleaf 逐个取回不超过 64 MiB 的可见远端文件，核验后生成缩略图。更大的文件可在首次预览后生成缩略图。选中条目按空格快速查看，或用「临时打开」打开缓存副本。修改过的临时副本会保留。微信专用图片可放回后从原聊天查看。
4. 「放回原位」会校验完整字节，必要时补齐原路径目录，并保留路径上已有的不同内容。回填聊天附件后，可以回到原聊天打开。回填 Codex 或 Claude Code 时请先结束正在写入的会话。Harborleaf 保留会话索引和本机记录，原客户端的续接仍取决于版本和本机状态。
5. 到期清理只针对未修改的临时预览；想提前释放空间，可以在图库选择「清除临时预览副本」。要移出聊天附件的本机原件，先退出对应聊天应用，再从图库选择「移出本机原件…」。可以只留服务器副本，也可先另存到独立外盘。Harborleaf 完整读回服务器文件并核对清单和校验值，才移出原件；存在未归档硬链接时保留原件。要从原聊天再次打开，可先在图库「放回原位」。Codex、Claude Code 的会话日志和资源支持备份及回填，不能通过图库移出原件。
6. 每个备份都在服务器上保存原始文件及一条清单。清单记录原文件名、相对路径、体积和 SHA-256，Harborleaf 用它填充图库并核验取回的文件。换机或重装后，本机图库可能还是空的。用相同的协议、端点、账号和归档目录重新连接，点「补回图库记录」从清单恢复列表。选中条目预览时再按需取回文件。可选外盘备份中的 `attachment` 是原始字节，`record.json` 保存对应清单。
7. 退出对应的聊天应用后，在连接页点「移出所有本机原件…」即可批量移出已核验的微信和 WhatsApp 原件。Harborleaf 会同时检查 `xwechat_files` 和旧版微信 `2.0b4.0.9` 的 `MessageTemp` 中的迁移硬链接。路径齐全时回读核验服务器副本，补记各路径，再一起移出。找不齐路径的附件会留在本机。进度结束后会显示预计释放的空间。图库的「放回原位」会在两个目录重建指向同一文件的硬链接。

用仅授权账号可访问的归档目录。WebDAV 沿用 `harborleaf-v1` 布局，FTP、FTPS 和 SFTP 使用 `harborleaf-transfer-v1`。服务器保存原件和含路径的清单。归档无额外的客户端内容加密；移出本机后，远端副本仍保留。

Codex 的 `.jsonl` 和 `.jsonl.zst` 会话都可归档。macOS 沿用设置的最小文件年龄，会话日志不受最小体积限制。压缩会话可预览开头的内容，归档和放回使用原始 `.jsonl.zst` 文件。图库须使用支持该格式的版本才能显示这些压缩记录。

## Linux 和 Windows

选中可写连接，打开「附件归档」。服务器归档目录默认是 `Harborleaf-Archive`，能够直接从连接访问。换机后设置为之前使用的目录，再点「补回图库记录」。

手动备份时，选择来源应用和本机文件夹。可选择微信的 `xwechat_files`、WhatsApp 的 `Message/Media`、Codex 的 `.codex` 或 Claude Code 的 `.claude` 文件夹，也可以选择这些应用自定义的同类目录。先用「预览候选」确认待备份项，再点「立即备份」。图库随核验成功的文件更新，使用系统关联的应用打开已校验的预览副本。

---

On macOS, select a writable WebDAV, FTP, FTPS, or SFTP connection and open **Attachment Archive** in its connection page. Scheduled backups are off by default. Use HTTPS, FTPS, or SFTP for public servers. Plain HTTP and FTP require loopback or a supported private-network address. Archiving works without mounting the connection in Finder.

- Choose the archive folder, source apps, file types, age, and minimum size. A minimum size of `0 MiB` includes small WhatsApp videos. Chat databases and thumbnails stay on the Mac. **Preview Candidates** scans this Mac and estimates space savings without uploading or removing files. Use **Back Up Now** or a schedule to upload. The progress bar reports bytes for the current file's upload or verification readback. Scheduled backups run while Harborleaf is open.
- You can preview verified archives while a backup runs. Files appear in the gallery as each backup is committed. The connection page adds up the file sizes in the gallery records. Photos, videos, and PDFs use verified local copies for thumbnails when available. For remote-only files up to 64 MiB, Harborleaf fetches and verifies one visible original at a time, then keeps the small thumbnail. Larger files can display a thumbnail after an explicit preview. Select an entry and press Space for Quick Look, or choose **Open Temporary Copy**. Edited temporary copies are preserved. Use **Restore to Original Location** for WeChat-specific images, then open them from the chat. Restore verifies the file, recreates missing folders, and preserves different contents at the destination.
- Only unedited temporary previews expire; **Clear Temporary Preview Copy** frees their space sooner. To release an original chat attachment, quit the chat app and choose **Release Local Original**. You can keep only the server copy or save an additional copy on an external drive. Harborleaf reads back the remote bytes and checks the manifest before releasing the original. It leaves files with unaccounted hard links in place. Restore the file before opening it from the original chat. Codex and Claude Code transcripts and resources can be backed up and restored; their local originals cannot be released from the gallery.
- Each backup stores the original file and a manifest on the server. The manifest records its original name, relative path, size, and SHA-256. Harborleaf uses this information to fill the gallery and verify files it retrieves. After switching computers or reinstalling, use the same protocol, endpoint, account, and archive folder. Select **Recover Gallery Entries** to fill in the local list, then preview files on demand. An optional external drive backup holds the original bytes and its manifest.
- Quit the relevant chat apps, then choose **Remove All Local Originals…** on the connection page to remove verified WeChat and WhatsApp attachments in one batch. Harborleaf also checks for WeChat migration links in `xwechat_files` and the legacy `2.0b4.0.9` `MessageTemp` folder. It verifies the server copy and records all paths before removing a complete set of links. Attachments with unaccounted paths stay on the Mac. The batch summary estimates the space reclaimed. **Restore to Original Location** recreates hard links to the same file in both folders.

Use a private folder. WebDAV keeps the `harborleaf-v1` layout. FTP, FTPS, and SFTP use `harborleaf-transfer-v1`. The archive stores original bytes and manifests without adding client-side content encryption. Releasing a local original keeps the remote archive.

Both `.jsonl` and `.jsonl.zst` Codex sessions can be archived. On macOS, the configured minimum age applies to session logs regardless of their size. The gallery can preview the beginning of compressed sessions. Backup and restore preserve the original `.jsonl.zst` file. Viewing compressed entries in the gallery requires a version that supports the format.

## Linux and Windows

Open **Attachment Archive** on a writable connection. The default server archive folder is `Harborleaf-Archive`. To find earlier backups on another computer, set the same folder, then choose **Recover Gallery Entries**.

To run a manual backup, choose a source app and its local folder. Select WeChat’s `xwechat_files`, WhatsApp’s `Message/Media`, Codex’s `.codex`, or Claude Code’s `.claude` folder, or the equivalent custom folder. **Preview Candidates** shows what matches before you choose **Back Up Now**. The gallery updates as files pass verification. Preview uses your system’s associated viewer to open a verified local copy.

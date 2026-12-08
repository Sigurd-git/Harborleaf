# macOS 附件归档 / Attachment Archive

在 macOS 的 Harborleaf 中选中可写的 WebDAV、FTP、FTPS 或 SFTP 连接，在详情页找到「附件归档」。归档设置按连接保存，开启后可直接运行，无需先挂载到 Finder。对公网服务使用 HTTPS、FTPS 或 SFTP。明文 HTTP 和 FTP 仅允许回环和受支持的私网数字地址。

1. 选择归档目录、来源应用、类型、文件年龄和大小。要归档较小的 WhatsApp 视频，可将最小体积设为 `0 MiB` 并选中视频。微信和 WhatsApp 仅扫描已知的原件目录，消息数据库、聊天记录和缩略图留在本机。选择 Codex 或 Claude Code 后，可以备份符合规则的会话原件和可识别资源，并按标题、项目、时间和会话 ID 搜索。
2. 点「预览候选」查看候选和预计可释放空间，再选「立即备份」或开「定时增量备份」。Harborleaf 运行时按计划上传并完整读回校验，重开时按上次尝试时间检查。想在登录后运行，可以开启 Harborleaf 的登录启动设置。
3. 搜索或打开归档图库。可见的照片、视频和 PDF 会用 macOS 生成内容缩略图，优先使用已经校验的本机副本。对于仅远端保存、大小不超过 64 MiB 的可见文件，Harborleaf 逐个取回并校验，生成后只留小图。更大的远端文件在首次预览后也能显示缩略图。选中条目按空格快速查看，或用「临时打开」打开缓存中的副本。修改过的临时副本会保留。微信专用图片可放回后从原聊天查看。
4. 「放回原位」会校验完整字节，必要时补齐原路径目录，并保留路径上已有的不同内容。回填聊天附件后，可以回到原聊天打开。回填 Codex 或 Claude Code 时请先结束正在写入的会话。Harborleaf 保留会话索引和本机记录，原客户端的续接仍取决于版本和本机状态。
5. 移出聊天原件需要单独确认。先退出对应应用，再选择一块独立的本机外盘。Harborleaf 验证远端对象和清单，在外盘的 `Harborleaf-Archive` 下另存并验证副本，然后才移出原件。存在未归档硬链接时保留原件。若操作中断，可以在连接页放回原件。会话日志和资源支持备份及回填，移出入口仅用于聊天附件。
6. 本机索引丢失时，用相同的协议、端点、账号和归档目录建立连接，再选择「重建索引」。外盘备份中的 `attachment` 是原始字节，`record.json` 保存原相对路径、大小和 SHA-256。

用仅授权账号可访问的归档目录。WebDAV 沿用 `harborleaf-v1` 布局，FTP、FTPS 和 SFTP 使用 `harborleaf-transfer-v1`。服务器保存原件和含路径的清单。归档无额外的客户端内容加密；移出本机后，远端副本仍保留。

---

On macOS, select a writable WebDAV, FTP, FTPS, or SFTP connection and open **Attachment Archive** in its connection page. Scheduled backups are off by default. Use HTTPS, FTPS, or SFTP for public servers. Plain HTTP and FTP require loopback or a supported private-network address. Archiving works without mounting the connection in Finder.

- Choose the archive folder, source apps, file types, age, and minimum size. A minimum size of `0 MiB` includes small WhatsApp videos. Chat databases and thumbnails stay on the Mac. Codex and Claude Code transcripts and recognized resources can be searched by title, project, date, or session ID. Choose **Preview Candidates**, **Back Up Now**, or **Scheduled Incremental Backup**. A schedule runs while Harborleaf is open.
- The gallery shows content thumbnails for visible photos, videos, and PDFs. It uses verified local copies first. For remote-only files up to 64 MiB, Harborleaf fetches and verifies one visible original at a time, then keeps only the small thumbnail. Larger remote files can display a thumbnail after an explicit preview. Select an entry and press Space for Quick Look, or choose **Open Temporary Copy**. Edited temporary copies are preserved. Use **Restore to Original Location** for WeChat-specific images, then open them from the chat. Restore verifies the file, recreates missing folders, and preserves different contents at the destination.
- To free space, quit the chat app and choose **Release Local Original**. Choose an external physical drive. Harborleaf verifies the remote copy and the external copy before releasing the original. It leaves files with unaccounted hard links in place. Interrupted releases can be rolled back from the connection page. Codex and Claude Code transcripts and resources can be backed up and restored. The option to release a local original applies to chat attachments.
- **Rebuild Index** reconstructs the catalog from the same protocol, endpoint, account, and folder. The external drive holds the original bytes and a manifest with the relative path, size, and SHA-256.

Use a private folder. WebDAV keeps the `harborleaf-v1` layout. FTP, FTPS, and SFTP use `harborleaf-transfer-v1`. The archive stores original bytes and manifests without adding client-side content encryption. Releasing a local original keeps the remote archive.

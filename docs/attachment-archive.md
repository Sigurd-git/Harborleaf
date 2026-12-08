# macOS 附件归档 / Attachment Archive

在 Harborleaf 中选中一条可写的 WebDAV 连接，在详情页找到「附件归档」。每条连接分别设置，默认不运行。首版支持 HTTPS 和使用数字地址的私有网络 HTTP（如本机与局域网）；公共服务请配置 HTTPS。无需先挂载到 Finder。FTP、SFTP、微信内提示和 Codex / Claude Code 会话不在本版范围。

1. 选择 WebDAV 归档目录、来源应用、附件类型、文件年龄和大小。微信只处理已知文档、原图和原视频路径；WhatsApp 只处理已知媒体目录。当前规则不读取消息数据库，不从数据库推断聊天名；加密格式的微信图片可以原样还回应用。
2. 点「预览候选」查看数量和预计空间，再选「立即备份」或开启「定时增量备份」。定时只上传；Harborleaf 运行才会检查计划，重开时按上次尝试时间补查。可通过 Harborleaf 现有的登录启动设置让它自动运行。
3. 在本连接内按文件名、来源应用或日期搜索。「临时打开」使用 Harborleaf 的缓存；修改过的临时副本不会按期清除。微信专用图片格式在 Finder 中显示，如需观看请点「放回原位」后从原聊天打开。「放回原位」校验完整文件，并且不覆盖原路径上不同的文件。若应用删除了原目录，先在 app 中重新建立该目录，Harborleaf 不会盲目重建一个账户。
4. 「移出本机」只在手动确认后运行。先退出对应聊天应用，接上独立硬盘。Harborleaf 校验 WebDAV 对象和清单，在外置盘的 `Harborleaf-Archive` 下另存并验证副本，最后才移出。无法覆盖所有硬链接时保留本机文件。若移出中断，连接页提示「放回原件」；成功前不会清除中断记录。
5. 本机索引丢失时，用相同的 WebDAV 端点、账号和归档目录建立连接，选择「重建索引」。外置盘的每个备份目录对应一个归档条目；其中 `attachment` 是原始字节，`record.json` 包含原路径、文件大小和 SHA-256，也可据此手动恢复。

存储使用专用 `harborleaf-v1` 目录。附件按 SHA-256 存储，条目写入独立清单，不因聊天清理而删除。使用私有 WebDAV 目录：服务器保存原始文件及含原路径的清单，Harborleaf 不另做内容加密、不创建公开链接。请检查该目录的访问权限和服务器端备份。

---

On macOS, select a writable WebDAV connection and open **Attachment Archive** in its connection page. Each connection is configured separately; scheduled backups are off by default. Use HTTPS for public servers. HTTP is supported only for loopback or numeric addresses on private networks. The archive does not require a Finder mount.

- Choose the archive folder, source apps, file types, age, and minimum size. The archive does not read chat databases or index conversation names. Choose **Preview Candidates**, **Back Up Now**, or **Scheduled Incremental Backup**. A schedule runs while Harborleaf is open. The existing launch-at-login setting can start Harborleaf.
- Search this connection by filename, app, or date. **Open Temporary Copy** downloads into Harborleaf’s cache; edited copies are preserved. WeChat-specific images can be restored and viewed in WeChat. **Restore to Chat** verifies the file and never replaces different contents at the original path.
- To free space, quit the chat app and choose **Release Local Original**. You must choose a separate disk; Harborleaf verifies the WebDAV copy and the disk copy before releasing the original. It leaves files with additional hard links in place. If interrupted, **Restore Original** rolls the release back.
- **Rebuild Index** reconstructs the catalog from the same WebDAV endpoint, account, and archive folder. The separate drive holds the original bytes and a manifest with the original path, size, and SHA-256.

Use a private folder. Harborleaf stores the original bytes with no added content encryption and creates no public links. This release does not include FTP/SFTP archiving, chat annotations, or Codex/Claude Code histories.

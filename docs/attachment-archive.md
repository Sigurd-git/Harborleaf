# 旧版附件和会话备份 / Existing attachment and session backups

新版 Harborleaf 已移除微信、WhatsApp、Codex 和 Claude Code 的专用备份、定时任务、图库和回填入口。升级会保留服务器归档、外接磁盘副本、本机清单和旧设置，不会转换或清理这些数据。通用网盘连接可继续访问服务器允许浏览的文件。

在 macOS 上，可用 [Modleaf](https://github.com/Sigurd-git/Modleaf) 的各应用归档插件导入旧清单。迁移前请保留完整的服务器归档目录和本机记录。

- 服务器目录默认叫 `Harborleaf-Archive`，也可以是旧设置中指定的目录。保留内含文件和清单的布局。旧版 WebDAV 使用 `harborleaf-v1`，FTP、FTPS 和 SFTP 使用 `harborleaf-transfer-v1`。外接盘副本中的 `attachment` 是原始文件，配套的 `record.json` 保存文件名、路径和校验信息。
- macOS 本机记录默认在 `~/Library/Application Support/Harborleaf/AttachmentArchive`，Linux 在 `${XDG_CONFIG_HOME:-~/.config}/harborleaf/attachment-archive`，Windows 在 `%LOCALAPPDATA%\Harborleaf\attachment-archive`。
- 如果旧版曾用「移出本机原件」，服务器可能是唯一副本。先在独立工具中验证它能读取旧清单，并取回一份样本核对文件大小与 SHA-256。需要时可用支持旧布局的 Harborleaf 版本还原。确认取回的文件可用后，再考虑整理旧数据。

## English

Harborleaf no longer includes the tools that backed up, scheduled, browsed, or restored WeChat and WhatsApp attachments or Codex and Claude Code sessions. Upgrading leaves server archives, external-drive copies, local records, and old settings in place. Your usual Harborleaf connection can still browse files the server makes accessible.

On macOS, the app-specific plugins in [Modleaf](https://github.com/Sigurd-git/Modleaf) can import existing manifests. Keep a copy of the full server archive and local records during migration.

- Look for the server folder configured in the old app. Its default name was `Harborleaf-Archive`. Keep the files and manifests together. Earlier versions used `harborleaf-v1` on WebDAV and `harborleaf-transfer-v1` on FTP, FTPS, and SFTP. On an external disk, `attachment` contains the original file and `record.json` contains its original name, path, and checksum.
- Local records are under `~/Library/Application Support/Harborleaf/AttachmentArchive` on macOS, `${XDG_CONFIG_HOME:-~/.config}/harborleaf/attachment-archive` on Linux, and `%LOCALAPPDATA%\Harborleaf\attachment-archive` on Windows.
- If you used **Remove Local Original**, the server may contain the only remaining copy. Check that the dedicated tool can read the old manifests and retrieve a sample, then verify its size and SHA-256. You can restore from a Harborleaf version that supports the old layout if needed. Verify the recovered files before cleaning up any copies.

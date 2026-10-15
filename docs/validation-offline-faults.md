# CloudMount 独立真实服务故障恢复验收

状态：`passed`。运行时间：2026-10-14T21:42:15.469110+00:00。

使用独立 loopback 协议 fixture、私有 stdin 配置和每项独立 Store/volume UUID。
通过条件：真实服务以 91 退出且边界日志匹配；队列 ID 稳定，SQLite/WAL 完整，
本地与远端字节一致，无重复冲突副本，远端停机后的 Darwin NFS 实际读取一致，
最终 pending=0，测试挂载与进程正常清理。

服务 SHA-256：`9f76b410b2cd00a027fffb982c74889ba2753cc9230e1a348e20b179b37e8db4`。

| 实际崩溃边界 | WebDAV | FTP | SFTP | 实际退出码 |
|---|---|---|---|---:|
| after-snapshot-commit | [通过](/Users/sigurd/Documents/Projects/cloudmount/.test-work/offline-faults/d2921f94110e43459ca43b8a8de2dadb/webdav-after-snapshot-commit-612f986b/result.json) | [通过](/Users/sigurd/Documents/Projects/cloudmount/.test-work/offline-faults/d2921f94110e43459ca43b8a8de2dadb/ftp-after-snapshot-commit-66336f20/result.json) | [通过](/Users/sigurd/Documents/Projects/cloudmount/.test-work/offline-faults/d2921f94110e43459ca43b8a8de2dadb/sftp-after-snapshot-commit-b235e49f/result.json) | 91 |
| before-remote-mutation | [通过](/Users/sigurd/Documents/Projects/cloudmount/.test-work/offline-faults/d2921f94110e43459ca43b8a8de2dadb/webdav-before-remote-mutation-8d6006a5/result.json) | [通过](/Users/sigurd/Documents/Projects/cloudmount/.test-work/offline-faults/d2921f94110e43459ca43b8a8de2dadb/ftp-before-remote-mutation-02e545e1/result.json) | [通过](/Users/sigurd/Documents/Projects/cloudmount/.test-work/offline-faults/d2921f94110e43459ca43b8a8de2dadb/sftp-before-remote-mutation-d1b39e09/result.json) | 91 |
| after-remote-mutation | [通过](/Users/sigurd/Documents/Projects/cloudmount/.test-work/offline-faults/d2921f94110e43459ca43b8a8de2dadb/webdav-after-remote-mutation-228c94bc/result.json) | [通过](/Users/sigurd/Documents/Projects/cloudmount/.test-work/offline-faults/d2921f94110e43459ca43b8a8de2dadb/ftp-after-remote-mutation-5af09db4/result.json) | [通过](/Users/sigurd/Documents/Projects/cloudmount/.test-work/offline-faults/d2921f94110e43459ca43b8a8de2dadb/sftp-after-remote-mutation-8004f0ea/result.json) | 91 |
| after-base-rename | [通过](/Users/sigurd/Documents/Projects/cloudmount/.test-work/offline-faults/d2921f94110e43459ca43b8a8de2dadb/webdav-after-base-rename-7b14a351/result.json) | [通过](/Users/sigurd/Documents/Projects/cloudmount/.test-work/offline-faults/d2921f94110e43459ca43b8a8de2dadb/ftp-after-base-rename-0ec9ca67/result.json) | [通过](/Users/sigurd/Documents/Projects/cloudmount/.test-work/offline-faults/d2921f94110e43459ca43b8a8de2dadb/sftp-after-base-rename-767c7562/result.json) | 91 |
| before-upload-commit | [通过](/Users/sigurd/Documents/Projects/cloudmount/.test-work/offline-faults/d2921f94110e43459ca43b8a8de2dadb/webdav-before-upload-commit-2e6dbeca/result.json) | [通过](/Users/sigurd/Documents/Projects/cloudmount/.test-work/offline-faults/d2921f94110e43459ca43b8a8de2dadb/ftp-before-upload-commit-6e1a2ff4/result.json) | [通过](/Users/sigurd/Documents/Projects/cloudmount/.test-work/offline-faults/d2921f94110e43459ca43b8a8de2dadb/sftp-before-upload-commit-f508beaf/result.json) | 91 |
| after-upload-commit | [通过](/Users/sigurd/Documents/Projects/cloudmount/.test-work/offline-faults/d2921f94110e43459ca43b8a8de2dadb/webdav-after-upload-commit-e6707b07/result.json) | [通过](/Users/sigurd/Documents/Projects/cloudmount/.test-work/offline-faults/d2921f94110e43459ca43b8a8de2dadb/ftp-after-upload-commit-68ad909d/result.json) | [通过](/Users/sigurd/Documents/Projects/cloudmount/.test-work/offline-faults/d2921f94110e43459ca43b8a8de2dadb/sftp-after-upload-commit-56a1bc0f/result.json) | 91 |

执行：`uv run python scripts/validate-offline-faults.py --run --kind all`。
`--kind webdav/ftp/sftp` 或 `--boundary 边界` 可限定复验；默认仅准备。
每个 result.json 保存原始状态与持久化证据；总报告 cases[].evidence 保存相同证据。
脚本与 Swift 0.2 宿主均给离线服务正常关闭最多 20 秒；超时行为单列为发现。
进程清理仅针对本次启动的 Popen；仅正常卸载本次 NFS 测试挂载。
未操作生产 CloudMount、rclone、用户挂载或 UI。
本验收覆盖单文件上传的六个边界，不代表 rename/delete、冲突解决或断电硬件持久性验收。

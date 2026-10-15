# CloudMount 独立真实服务故障恢复验收

状态：`passed`。运行时间：2026-10-15T01:39:46.423736+00:00。

使用独立 loopback 协议 fixture、私有 stdin 配置和每项独立 Store/volume UUID。
通过条件：真实服务以 91 退出且边界日志匹配；队列 ID 稳定，SQLite/WAL 完整，
本地与远端字节一致，无重复冲突副本，远端停机后的 Darwin NFS 实际读取一致，
最终 pending=0，测试挂载与进程正常清理。

服务 SHA-256：`80eb719d4626dc70c8de213ffa5ba99a96a73e6d107303805f8e53b7cc3a6c50`。

| 实际崩溃边界 | WebDAV | FTP | SFTP | 实际退出码 |
|---|---|---|---|---:|
| after-snapshot-commit | 未运行 | 未运行 | [通过](/Users/sigurd/Documents/Projects/cloudmount/.test-work/offline-faults/b464786859ae441b9415bd9ba24c757c/sftp-after-snapshot-commit-c24fa737/result.json) | 91 |
| before-remote-mutation | 未运行 | 未运行 | [通过](/Users/sigurd/Documents/Projects/cloudmount/.test-work/offline-faults/b464786859ae441b9415bd9ba24c757c/sftp-before-remote-mutation-a41c87e2/result.json) | 91 |
| after-remote-mutation | 未运行 | 未运行 | [通过](/Users/sigurd/Documents/Projects/cloudmount/.test-work/offline-faults/b464786859ae441b9415bd9ba24c757c/sftp-after-remote-mutation-98e43227/result.json) | 91 |
| after-base-rename | 未运行 | 未运行 | [通过](/Users/sigurd/Documents/Projects/cloudmount/.test-work/offline-faults/b464786859ae441b9415bd9ba24c757c/sftp-after-base-rename-af9efc1a/result.json) | 91 |
| before-upload-commit | 未运行 | 未运行 | [通过](/Users/sigurd/Documents/Projects/cloudmount/.test-work/offline-faults/b464786859ae441b9415bd9ba24c757c/sftp-before-upload-commit-1b85d862/result.json) | 91 |
| after-upload-commit | 未运行 | 未运行 | [通过](/Users/sigurd/Documents/Projects/cloudmount/.test-work/offline-faults/b464786859ae441b9415bd9ba24c757c/sftp-after-upload-commit-fd03ae2e/result.json) | 91 |

执行：`uv run python scripts/validate-offline-faults.py --run --kind all`。
`--kind webdav/ftp/sftp` 或 `--boundary 边界` 可限定复验；默认仅准备。
每个 result.json 保存原始状态与持久化证据；总报告 cases[].evidence 保存相同证据。
脚本与 Swift 0.2 宿主均给离线服务正常关闭最多 20 秒；超时行为单列为发现。
进程清理仅针对本次启动的 Popen；仅正常卸载本次 NFS 测试挂载。
未操作生产 CloudMount、rclone、用户挂载或 UI。
本验收覆盖单文件上传的六个边界，不代表 rename/delete、冲突解决或断电硬件持久性验收。

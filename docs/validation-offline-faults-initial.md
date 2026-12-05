# Harborleaf 独立真实服务故障恢复验收

状态：`passed`。运行时间：2026-10-14T19:20:45.968867+00:00。

使用独立 loopback 协议 fixture、私有 stdin 配置和每项独立 Store/volume UUID。
通过条件：真实服务以 91 退出且边界日志匹配；队列 ID 稳定，SQLite/WAL 完整，
本地与远端字节一致，无重复冲突副本，远端停机后的 Darwin NFS 实际读取一致，
最终 pending=0，测试挂载与进程正常清理。

服务 SHA-256：`5b3f8c5e812b6024bd3714b9ad9e7ce861eaf2c2756b7c4cd2e4d2dbda9efac1`。

| 实际崩溃边界 | WebDAV | FTP | SFTP | 实际退出码 |
|---|---|---|---|---:|
| after-snapshot-commit | [通过](validation-offline-faults.json) | [通过](validation-offline-faults.json) | [通过](validation-offline-faults.json) | 91 |
| before-remote-mutation | [通过](validation-offline-faults.json) | [通过](validation-offline-faults.json) | [通过](validation-offline-faults.json) | 91 |
| after-remote-mutation | [通过](validation-offline-faults.json) | [通过](validation-offline-faults.json) | [通过](validation-offline-faults.json) | 91 |
| after-base-rename | [通过](validation-offline-faults.json) | [通过](validation-offline-faults.json) | [通过](validation-offline-faults.json) | 91 |
| before-upload-commit | [通过](validation-offline-faults.json) | [通过](validation-offline-faults.json) | [通过](validation-offline-faults.json) | 91 |
| after-upload-commit | [通过](validation-offline-faults.json) | [通过](validation-offline-faults.json) | [通过](validation-offline-faults.json) | 91 |

发现：6 项 SFTP 离线关闭已确认 HTTP shutdown 成功，但正常退出耗时超过 Swift 宿主的 10 秒退出期限。上传故障恢复通过；此项属于关闭时限问题。
位置：Sources/HarborleafCore/MountEngine.swift:265, Sources/HarborleafCore/MountEngine.swift:465, Engine/internal/store/store.go:446, Engine/internal/store/sync.go:126, Engine/internal/remote/rclone.go:146。
建议：主代理核对离线重连期间的 shutdown 取消/等待路径与宿主退出期限；本代理未改 Engine 或 Swift。后台重连是静态代码所指的候选原因，尚未用堆栈确认。

执行：`uv run python scripts/validate-offline-faults.py --run --kind all`。
`--kind webdav/ftp/sftp` 或 `--boundary 边界` 可限定复验；默认仅准备。
表格链接指向随包提供的 validation-offline-faults.json；按 cases[].kind 与 cases[].boundary 定位每项原始状态与持久化证据。工作目录中的 result.json 保留同项证据。
脚本给服务正常关闭最多 20 秒；超过宿主 10 秒期限的实测关闭行为单列为发现。
进程清理仅针对本次启动的 Popen；仅正常卸载本次 NFS 测试挂载。
未操作生产 Harborleaf、rclone、用户挂载或 UI。
本验收覆盖单文件上传的六个边界，不代表 rename/delete、冲突解决或断电硬件持久性验收。

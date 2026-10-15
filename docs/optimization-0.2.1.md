# CloudMount 0.2.1 本机变更与验证

本机 Apple Silicon 版本。本记录区分此前同一工作区的性能测试、界面实际观察和本次永久删除变更；不把构建成功当作界面生效，也不把本地回环吞吐当作真实服务器承诺。

## 性能证据

原始报告位于 `.test-work/optimization-0.2.1/`。`final-matrix.json` 记录 SFTP、WebDAV、FTP、80 ms 延迟及忽略条件请求的 WebDAV 六轮成功退出；每轮包含断网、服务重启和联网回放，逐字节核对。`passed` 表示功能数据验证成功，不代表全部性能门槛通过。

| 场景 | 4 KiB 文件数 | 本地小文件持久保存 | 保存至远端队列清空 | 64 MiB 首次远端读取 |
| --- | ---: | ---: | ---: | ---: |
| 本轮改造前 WebDAV | 4,096 | 19.189 s | 122.395 s | 0.604 s |
| 优化后 WebDAV | 4,096 | 9.705 s | 62.008 s | 0.702 s |
| 优化后 SFTP | 4,096 | 15.073 s | 123.851 s | 3.941 s |
| WebDAV，fixture 注入 80 ms 延迟 | 256 | 0.410 s | 8.791 s | 0.747 s |
| SFTP，fixture 注入 80 ms 延迟 | 256 | 0.524 s | 46.830 s | 181.122 s |

数据分别来自 `baseline-webdav.json`、`final-webdav.json`、`final-sftp.json`、`final-webdav-80ms.json`、`final-sftp-80ms.json` 的 online.timings。基线是该轮优化前的离线引擎，不是 0.1.1；各次主机负载不同，结果不是严格隔离的因果对照。

WebDAV 小文件保存与远端完成耗时约减半。大文件 WebDAV 本轮 0.702 s 比 0.604 s 慢约 16%，高延迟 SFTP 首次读取仍慢。WebDAV online/offline/resume 缓存目录 P95 分别 12.992 / 36.013 / 116.430 ms；SFTP 为 17.823 / 73.586 / 29.977 ms，仍有阶段超出 50 ms 目标。因此不能宣称所有性能门槛已经达到。请求、内存、具体协议实现和故障证据继续以各原始报告为准。

## 界面与集成

- 详情区域长说明按实际可用宽度换行，窄窗保留完整文字。三项离线操作已在 Finder 项目右键中提供。
- Finder 使用六种状态图标。普通 Finder 在暂时停用 iRightMenu Pro 和微信输入法 Finder 扩展后实际出现六种图标，打开窗口中状态更新也可见；用户随后授权优先 CloudMount 图标并停用这两个扩展。主应用和输入法本身不受此开关影响。详见 `finder-optimization-0.2.1.md`。
- NFS export 使用连接名，并采用 nobrowse，入口保留 `~/CloudMount/<连接>`，不伪造远端 IP 或本地磁盘类型。
- Sheru 0.1.17 主题模式可通过 CloudMount connector 使用标准 Delete…；原生 Move to Trash 不调用扩展删除 API。当前仍未证实该版本在任一视图显示扩展 commands.list 菜单或 per-file 状态图标。详见 `../integrations/sheru/README.md`。

## Build 6：统一永久删除

用户明确选择所有 CloudMount 连接永久删除。Finder 自定义菜单改为“永久删除…”并由主应用显示确认；默认按钮为取消。Sheru 仅使用宿主标准 Delete… 确认，调用相同持久队列。旧 trash 请求拒绝，不能自动转换为永久删除。

文件和已知递归目录可离线登记删除，恢复联网后提交；未知目录需联网枚举，不能当空目录删除。每次删除使用持久 operationID；重试不能删除后来同名新建的项目。远端修改、目录新增、响应丢失等情况继续进行核验和冲突处理。不会新建 CloudMount 回收记录；历史回收内容和恢复接口保留，不在升级中清空。

该改动解决 Sheru 主题确认语义与实际动作不一致。它不会改变 Sheru 原生 Move to Trash 对系统 NFS 废纸篓能力的要求；该入口仍不作为可用删除入口。

实际构建、安装与本轮删除验收结果见 `permanent-delete-0.2.1.md`。

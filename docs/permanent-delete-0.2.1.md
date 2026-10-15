# CloudMount 0.2.1 build 6：永久删除验证

> 0.2.2 延续本文的永久删除策略。按用户后续选择，Sheru 已恢复原生模式；本文主题模式截图与操作结果仅是 0.2.1 验收历史。当前状态见 [0.2.2 验收](optimization-0.2.2.md)。

本轮按用户选择将所有连接删除统一为永久删除；历史回收记录保持可恢复。不会在安装时删除用户文件或清空历史内容。

## 行为

- Finder 右键“永久删除…”由主应用显示确认，默认取消；原选区固定，根目录禁止删除。多选父/子目录时合并重复范围，每个路径有稳定操作 ID。
- Sheru 的 CloudMount connector 仅通过标准 fs.delete，保留主题模式的 Delete… 不可撤销确认。原生 Move to Trash 仍不支持 NFS 废纸篓；没有修改 Sheru 本体。
- CLI/服务新增 delete；旧 trash 请求明确拒绝，不悄悄改为永久删除。
- 递归目录在同一本地事务登记，已知目录支持离线删除，未知目录须联网枚举。删除前不为回收目的下载文件。远端版本冲突保护保留。
- 重试复用 operationID；本地事务、响应丢失和新建同名文件均须通过专项验证。
- 历史回收目录、SQLite 元数据和 restore 接口保留，只提供恢复旧记录。

## 自动化与实挂载验证

- 完整 Go `go test -p 1 ./...` 通过；Store 用时 81.526 s，包含递归删除事务、冲突保护、响应丢失、进程中断和历史恢复测试。日志：`.test-work/optimization-0.2.1/go-delete-full.log`。
- 最终完整 Swift 74 项通过，8.361 s。真实 Swift → 系统 NFS → Go 服务 → 临时 WebDAV 覆盖暂停、重启、联网回放、原路径删除、同名立即重建、热目录缓存、子目录递归删除、父目录被普通文件替代后旧 ID 重试。日志：`delete-swift-final.log`。
- Finder 主应用编译、宿主/扩展队列契约、六种图像以及 arm64/x86_64 扩展编译通过。日志：`finder-delete-checks.log`。
- Sheru 随包 runner 的模拟桥接测试通过；模拟不作为真实服务器验证证据。

## 删除后的目录缓存修复

build 5 在实际安装后的 runner → CLI → NFS → WebDAV 验证中成功删除了远端文件，但立即通过 NFS 创建同名文件出现 `ESTALE`。此失败保留在 `installed-sheru-delete.log`。

关闭所有目录属性缓存虽能消除错误，但 256 × 4 KiB 文件本地保存由默认缓存的 0.467 / 0.573 s 变为 1.625 / 1.145 s，因此没有采用该配置。重新读取目录在冷缓存下有效，在已枚举的热目录下仍会保留旧句柄；`fsync` 也不能解决。

build 6 保留原挂载缓存参数，仅在删除控制请求前后刷新受影响的父目录：持有逐层无符号链接打开的目录 fd，校验它确实属于该连接的 NFS export，发送同权限值 SETATTR。当前 Store.Chmod 只返回属性，不改权限、时间戳或同步队列；NFS WCC 属性让系统识别父目录变化并清除旧名称缓存。普通文件保存没有增加这项调用。若服务已经确认删除，随后目录刷新失败只记录诊断，不把已接受的删除报告为未执行。

实现依据为 [Apple NFS SETATTR 与缓存处理](https://github.com/apple-oss-distributions/NFS/blob/93733ffccece4daee73bf6306b291d1ae69130c0/kext/nfs_vnops.c)，并由本机真实 NFS 测试核验。该措施限定于 CloudMount 的已验证自有挂载，不对其他文件系统发送 chmod。

## 界面实测

- Sheru 0.1.17 当前主题视图的 CloudMount 测试连接右键显示 `Delete…`，确认框实际显示 `Delete Permanently`、远端没有回收站以及不可撤销。点击 Cancel 后原测试文件保留。未点击真实用户文件的最终删除按钮。
- Finder build 5 已实际显示 `永久删除…`，点击后由主应用显示所选测试文件和永久删除说明，默认取消。取消保留原文件。
- 旧回收记录实际在升级后可见并成功恢复，恢复后的测试文件与原 SHA-256 一致，没有覆盖同名项目。

## 最终安装与收尾

已安装 `/Applications/CloudMount.app` 0.2.1 build 6。签名通过 strict/deep 校验，安装目录全部可执行文件与构建 manifest 的 SHA-256 相同，源码指纹亦一致。旧应用备份在 `dist/CloudMount-backup-20261014-200713.app`。

安装后的 Sheru 随包 runner 加载已安装 connector，实际执行已安装 cloudmountctl，对独立临时 WebDAV/NFS 文件完成：列目录、永久删除、服务器端文件消失、历史回收记录不增加、立即通过默认缓存 NFS 重建同名文件、携带旧 operationID 重试后新文件仍完整。9 次真实 CLI 请求均成功。记录：`installed-sheru-delete-build6.log`、`installed-sheru-delete.json`。该测试没有使用模拟 CLI 响应；也不等同于点击 Sheru 最终 Delete 按钮，UI 只验证确认框和取消分支。

build 6 的普通 Finder 窗口实际显示 CloudMount 灰色云状态图标；项目右键的使离线可用、仅在线、释放本地空间、立即同步、永久删除五项均启用。永久删除菜单进入主应用确认框，取消后 3 字节测试文件仍在。侧栏显示 CloudMount 收藏入口，没有 127.0.0.1 服务器分组。主窗口完整显示离线和永久删除说明。

MSTE 使用原连接 UUID、原挂载路径和本机 OpenSSH 自动恢复，实测在线且 queued/uploading/errors/conflicts 均为 0；`ssh -O check <已有别名>`（别名已匿名化）确认既有 master 进程仍为 48734。临时测试连接已从配置中移除（操作前私有备份），测试挂载和 WebDAV 服务已正常退出。测试缓存和证据保留。

iRightMenu Pro 与微信输入法 Finder 扩展保持用户已授权的停用状态，CloudMount Finder 扩展启用；输入法程序本身未关闭。Sheru 保留主题模式。Finder 系统的“移到废纸篓”项仍由系统提供，Sheru 原生 Move to Trash 仍不支持此 NFS 卷；应使用已验证的 CloudMount 永久删除入口。

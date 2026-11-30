# CloudMount 技术索引

面向开发者和维护者的材料入口。安装和使用请看 [使用指南](guide.md) 和 [按提示排错](troubleshooting.md)，版本变化见 [更新日志](../CHANGELOG.md)。本文和下面链接的材料不随安装包分发。

## 实现概览

界面使用 SwiftUI，文件访问使用 macOS 系统 NFS。Go 服务把目录、稳定文件 ID、内容范围、增量修改日志、固定规则和同步操作保存在 SQLite WAL 和本地内容库中，本地数据提交后才确认保存成功。FTP 和 SFTP 使用固定的 rclone 1.75.2 后端，WebDAV 使用支持 ETag 和条件请求的适配层。

大文件按需分段读取并流式落盘。从头到尾完成一致性核验后才标记为完整文件，只有完整下载的已有文件允许离线编辑。支持 RFC 6578 的 WebDAV 目录保存同步令牌并只合并变更，不支持时退回完整列举。

上传前检查远端变化。WebDAV 优先使用强 ETag 和条件提交。FTP、SFTP 和不支持条件请求的 WebDAV 在检查与提交之间仍有竞争窗口。SFTP 上传先写同目录临时文件，再用服务器的 `posix-rename@openssh.com` 提交，缺少该能力时拒绝写回。

本机 OpenSSH 模式调用 `/usr/bin/ssh`，使用 `BatchMode=yes` 和 `StrictHostKeyChecking=yes`，不改写 SSH 配置，卸载时不向已有的主连接发送 `-O exit`。有效目标、账户、根目录或 SSH 身份改变时，旧离线任务暂停回放。

连接配置经私有、取消链接的标准输入传给服务，不出现在命令行或日志中。控制接口和 NFS 数据端口只监听回环地址，控制接口使用随机令牌。NFS 本身不提供本机多用户之间的严格权限隔离。

## 构建与发布

| 材料 | 内容 |
| --- | --- |
| [发布操作](release.md) | 本地候选包、正式签名与公证、发布和回退验收 |
| [第三方许可证清单](third-party-licenses.md) | 随应用分发的许可证和来源边界 |
| [rclone 本地补丁](../Engine/third_party/rclone/PATCHES.md) | 固定版本 rclone 的改动说明 |

回归检查使用独立的回环服务器、测试账户和 `.test-work/` 目录。

```sh
swift test
cd Engine
go test ./...
go test -race ./internal/store ./internal/nfsserver
go vet ./...
cd ..
uv run python scripts/validate-offline.py --kind all --files 32 --cold-files 32
swift run cloudmount-ssh-check --offline-engine --many-small-files
```

## 接口与契约

| 材料 | 内容 |
| --- | --- |
| [离线服务契约](offline-service-contract.md) | 服务的控制接口、状态字段、身份恢复和永久删除 |
| [remote 契约](../Engine/internal/remote/README.md) | 各协议后端的版本检查、提交和能力约定 |
| [NFS 服务说明](../Engine/internal/nfsserver/README.md) | 本地 NFS 服务的实现约定 |
| Sheru 集成（已移除） | 0.2.17 之后不再维护，完整源码与说明保留在 [`archive/sheru` 分支](https://github.com/Sigurd-git/cloudmount/tree/archive/sheru/integrations/sheru) |

## 安全、数据与迁移

| 材料 | 内容 |
| --- | --- |
| [0.2 迁移说明](migration-0.2.md) | 从 0.1.1 更新、持久数据位置、身份锁定和本机交付 |
| [0.2.14 共享目录恢复](shared-directory-recovery-0.2.14.md) | 换节点后核验原共享目录的设计和边界 |
| [0.2.15 身份暂停时的离线访问](offline-identity-blocked-0.2.15.md) | 身份暂停期间的读取、冲突处理和恢复 |
| [永久删除策略](permanent-delete-0.2.1.md) | 统一永久删除和旧版回收记录 |
| [0.2.10 安全退出](unmount-0.2.10.md) | 卷占用诊断和退出流程 |
| [源应用调查](investigation.md) | 实现选择的调查依据 |

## 历版验收记录

下面是归档记录，只说明所标版本当时的行为和测试环境，不代表当前版本。全部在维护者的 Apple Silicon Mac 上完成，系统版本以各记录正文为准。同目录的 `validation-*.json` 是对应的脱敏数据。

| 版本 | 记录 |
| --- | --- |
| 0.2.13 | [拖放与自动编号](file-operations-0.2.13.md) |
| 0.2.12 | [文件操作验收](finder-actions-0.2.12.md) |
| 0.2.11 | [Finder 行为兼容表](finder-behavior-0.2.11.md) |
| 0.2.9 | [内容预览与打开方式](thumbnails-0.2.9.md) |
| 0.2.8 | [直接打开与原位编辑](local-open-0.2.8.md) |
| 0.2.7 | [收藏、删除与自定义挂载](usability-0.2.7.md) |
| 0.2.6 | [同步、读取与状态订阅](optimization-0.2.6.md) |
| 0.2.5 | [Sheru 原生状态徽标](sheru-badges-0.2.5.md) |
| 0.2.4 | [Marta 接入](marta-0.2.4.md)，该集成已停用 |
| 0.2.3 | [Sheru 原生菜单](sheru-native-0.2.3.md) |
| 0.2.2 | [性能验收](optimization-0.2.2.md)、[故障恢复](validation-faults-0.2.2.md) |
| 0.2.1 | [变更与验证](optimization-0.2.1.md)、[Finder 修复](finder-optimization-0.2.1.md)、[回收站调查](trash-compatibility-0.2.1.md)、[Sheru 集成调查](sheru-integration-research-0.2.1.md) |
| 0.2.0 | [验证记录](validation-0.2.md)、[Finder 验收](finder-validation.md)、[故障恢复](validation-offline-faults.md)、[故障恢复初次运行](validation-offline-faults-initial.md) |
| 0.1.1 | [本机验收](validation.md) |

# Harborleaf Linux 桌面版

[English](linux-gui.en.md)

Harborleaf 将服务器文件挂载到 Linux 文件管理器。桌面应用可以添加连接、下载离线文件、查看上传进度和处理冲突。同一压缩包也提供[命令行客户端](linux.md)。

## 安装

从 GitHub Releases 下载 Linux x86_64 压缩包和 `SHA256SUMS.txt`。先校验，再解压。在 Debian 或 Ubuntu 上安装 GTK 3、NFS 客户端、OpenSSH 和 PolicyKit 授权程序。

```sh
sha256sum --ignore-missing --check SHA256SUMS.txt
tar -xzf Harborleaf-0.2.22-linux-x86_64.tar.gz
cd Harborleaf-0.2.22-linux-x86_64
sudo apt install python3-gi gir1.2-gtk-3.0 nfs-common openssh-client pkexec
./harborleaf-gui
```

在桌面会话中运行 `./install-desktop.sh` 可以把 Harborleaf 加到应用菜单。之后请保留解压目录。桌面环境需要运行 PolicyKit 认证代理。同步服务以当前用户身份运行，挂载和卸载时会请求管理员授权。请在个人电脑或隔离的虚拟机中使用。其他能访问本机 NFS 端口的用户可以请求挂载文件。

## 复用本机 SSH 配置

打开**新建连接**，选择 **SFTP** 并勾选**使用本机 SSH 设置**。填入平常用 `ssh` 连接的主机别名和远程目录。Harborleaf 通过 OpenSSH 读取现有配置，并复用密钥、跳板机和活动的主连接。也可以指定另一份 SSH 配置文件。

新服务器的主机密钥需要先在终端核实并信任。如果私钥有口令，请先通过 SSH Agent 解锁。Harborleaf 使用非交互式 SSH。依次点击**测试连接**、**保存连接**和**连接**。也可以添加 WebDAV、FTP 和 FTPS 连接。

## 离线工作

在**文件**页右键点击文件并选择**下载以便离线使用**，或选择**保留此文件夹供离线使用**。等待状态显示已下载。可在 Harborleaf 或文件管理器中打开文件。服务器离线时，对已下载文件的编辑可以排队等待上传。**传输**页提供暂停、继续、重试和导出待同步文件的操作。需要卸载目录时，请在 Harborleaf 中断开连接。关闭窗口后，已挂载的连接会继续在后台同步。

## 对比图片冲突

在「文件冲突」中选「对比图片…」可直接核对静态 PNG 或 JPEG。并排查看两版，按需放大，或在尺寸相同时查看叠加和像素差异。文件修改、拍摄和生成时间分别显示。选「稍后决定」会保留冲突。要请 AI 看图，在比较窗口单独确认发送两张去除嵌入元数据的预览、图像尺寸、像素差异及可用时间。选用任一原版会再次校验两份内容。

## 用 AI 辅助合并冲突

在**设置**中启用 **AI 冲突建议**，在终端安装并登录 Claude Code 或 Codex，选择对应服务即可查看 CLI 路径及它返回的模型列表。可以刷新列表或手动输入模型 ID。在**冲突**页选择**询问 AI**获取建议，或选择**起草合并**生成草稿。发送前会确认处理所选文件的两个 UTF-8 版本。长文本按差异分段处理；全部成功后才能采用合并稿。保存前可以对照两个原文和草稿。Harborleaf 会重新检查内容是否变化，并将原本的本机版本保留为单独的文件。

**设置 → 语言**可以选择跟随系统、英语或简体中文。

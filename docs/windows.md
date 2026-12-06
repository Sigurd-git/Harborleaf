# Harborleaf Windows x64 使用指南

Windows 版面向 Intel／AMD 的 64 位 Windows（x86-64）。Harborleaf 通过 WinFsp 将服务器文件夹挂为资源管理器中的盘符，使用与 macOS 和 Linux 共用的离线引擎。

## 安装

1. 安装 **WinFsp 2.1** 的 Core 组件。驱动须与 Windows 系统架构匹配。安装驱动需要管理员权限，之后用普通账户打开 Harborleaf。[WinFsp 下载](https://github.com/winfsp/winfsp/releases/tag/v2.1)
2. 确认已安装 **Microsoft Edge WebView2 Runtime**。请选 x64 安装程序。[WebView2 下载](https://developer.microsoft.com/microsoft-edge/webview2/#download)
3. 解压 `Harborleaf-<版本>-windows-x86_64.zip`，从解压后的文件夹打开 `Harborleaf.exe`。请把随包的 `WebView2Loader.dll` 留在同一文件夹。候选包使用便携式 ZIP，Windows 可执行文件目前未做 Authenticode 签名。[GitHub Releases](https://github.com/Sigurd-git/Harborleaf/releases)

## 连接服务器

点击侧栏的「+」，选 WebDAV、FTP、FTPS 或 SFTP，填写地址、目录和账号。WebDAV 使用完整服务网址，FTP、FTPS 和 SFTP 使用主机名，并在单独的端口栏填写非默认端口。FTPS 使用显式 TLS。

SFTP 可用密码或 SSH 私钥。使用私钥时，在「高级选项」填写本机私钥文件的绝对路径，在密码栏填写私钥口令。Harborleaf 用 `%USERPROFILE%\.ssh\known_hosts` 核对 SFTP 服务器。可以先用 Windows OpenSSH 连接同一服务器，核对指纹后保存主机密钥。Windows 版使用显式服务器设置。

测试成功后保存连接，点击「连接」，再点「在资源管理器中打开」。可让 Harborleaf 自动选盘符，也可以在高级选项指定 D 到 Z 的盘符。盘符由启动 Harborleaf 的 Windows 用户使用。

## 离线编辑和同步

在连接详情的「断网也能用的文件」中点击「下载供离线使用」，输入相对于盘符根目录的文件或文件夹路径，例如 `notes\methods.md`。留空会保留整个盘符。等该项下载完成后，断网也可以通过盘符打开、编辑和保存。重新联机后，传输队列会自动上传修改。需要控制上传时，使用「暂停同步」和「继续同步」。

同一个文件在两边都修改时，连接详情会显示冲突。可以保留两个版本，或确认用本机版替换原路径的服务器版本。对于静态 PNG 或 JPEG，可在冲突卡上比较两张预览、叠加画面或查看像素差异。修改、拍摄和生成时间分别显示。在设置里选择 AI 服务、查看实际使用的 CLI 路径，并从可刷新的模型列表选择或手动输入模型 ID，在预览里确认后，才会发送去除嵌入元数据的预览及比较信息。拿不准时可关闭预览，稍后选择。两份 UTF-8 文本可以在「核对并合并文本」中手工编辑，也可以请所选模型给建议或起草合并。长文本按页查看和编辑，AI 分段处理差异。保存会写入整份草稿。保存时会重新核对两个版本，本机冲突副本仍保留。

服务器文件名要符合 Windows 文件命名规则才能出现在盘符中。删除文件会同步到服务器。断开前保存文件并关闭正在使用该盘符的编辑器。Harborleaf 将待上传修改保存在 `%LOCALAPPDATA%\Harborleaf`，请备份此目录后再迁移设备。密码由当前 Windows 用户的 DPAPI 保护，换电脑后需重新输入。

## 设置与构建

在侧栏的「设置」里选择简体中文、English 或跟随系统。浅色和深色外观跟随 Windows 设置。

在 Linux 上安装 Python 3.11 或更新版、`x86_64-w64-mingw32-gcc` 和 `release.json` 指定的 Go，然后运行 `bash scripts/build-windows.sh`。产物写入 `dist/windows`。可设置 `HARBORLEAF_OUTPUT_DIR` 指定其他目录，或用 `HARBORLEAF_WINDOWS_CC` 指定兼容的 Windows x64 C 编译器。

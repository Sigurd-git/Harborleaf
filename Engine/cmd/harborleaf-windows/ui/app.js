"use strict";

const words = {
  en: {
    archive: "Attachment archive", archiveDirectory: "Archive folder on server", archiveSave: "Save folder",
    archiveRecover: "Recover gallery entries", archiveSource: "Archive source", archiveChoose: "Choose source folder…",
    archiveExplain: "Each backup has a server manifest with its name, original path, size, and checksum. After switching computers or reinstalling, recover the local gallery entries from those manifests.",
    archiveFolderHint: name => `Choose the ${name} folder on this computer.`, archiveSearch: "Search archives",
    archiveGallery: (count, size) => `${count} archive records · ${size} total file size`, archiveLoading: "Loading archive gallery…",
    archiveEmpty: "Verified backups appear here as they finish.", archiveNoMatches: "No matching archives.",
    archivePreview: "Preview", archiveRetrieving: "Getting the verified copy…", archivePreviewUnavailable: "Preview unavailable",
    archiveInspect: "Preview candidates", archiveBackup: "Back up now", archiveScanning: "Finding backup candidates…",
    archiveBackingUp: "Backing up files… You can preview completed backups.", archiveRebuilding: "Reading archive manifests on the server…",
    archiveSaving: "Saving archive folder…", archiveCandidates: (count, size) => `${count} backup candidates · ${size}`,
    archiveBackedUp: (added, unchanged, skipped) => `${added} newly archived · ${unchanged} unchanged · ${skipped} skipped`,
    archiveRecovered: (added, skipped) => `Recovered ${added} gallery entries from server manifests · ${skipped} skipped`,
    archiveWeChatSwitch: "Switch WeChat backup here…", archiveWeChatSwitchTitle: "Switch WeChat backup here?",
    archiveWeChatSwitchBody: folder => `Future WeChat backups from this computer will use the server folder “${folder}” on this connection. Existing archived files stay where they are.`,
    archiveWeChatSwitchConfirm: "Switch destination", archiveWeChatSwitching: "Switching WeChat backup destination…",
    archiveWeChatSwitched: "Future WeChat backups from this computer will use this folder.",
    archive_invalid: "Check the archive folder and connection settings.", archive_failed: "Archive operation failed.",
    archive_checksum: "The server copy or manifest failed verification.", archive_missing: "The archive file or manifest could not be found.",
    archive_preview_type: "This archive format has no desktop preview.", archive_preview_changed: "The local preview copy has changed and was kept.",
    archive_conflict: "Archive publication conflicted with a server file.", archive_cancelled: "Archive operation cancelled.",
    archive_busy: "Wait for the current archive operation to finish.", archive_no_viewer: "No desktop viewer could open this file.",
    archive_wechat_bound: "This computer can back up WeChat attachments to only one location at a time. Use the existing backup location or switch WeChat backup here.",
    archive_wechat_busy: "A WeChat backup or destination change is in progress. Wait for it to finish and try again.",
    archive_wechat_binding: "Harborleaf could not read or save the WeChat backup destination on this computer.",
    unsupported: "This server cannot commit archive files safely.",
    connections: "Connections", newConnection: "New connection", editConnection: "Edit connection",
    loading: "Loading connections…", dismiss: "Dismiss", settings: "Settings", language: "Language",
    systemLanguage: "Use system language", save: "Save", cancel: "Cancel", remove: "Remove",
    emptyTitle: "Connect a server folder", emptyBody: "Open it in File Explorer and download the files you need before you go offline.",
    editorIntro: "Enter the details for the folder you want to use.", name: "Name", protocol: "Protocol",
    serviceURL: "Server URL", serverAddress: "Server address", port: "Port", serverFolder: "Folder on the server",
    account: "Account", password: "Password", keyPassword: "Private key passphrase",
    clearPassword: "Clear the saved password or passphrase", keepPassword: "Leave blank to keep the saved value",
    targetNote: "Create a new connection to use a different server, folder or account.",
    advanced: "Advanced options", driveLetter: "Drive letter", autoDrive: "Choose automatically",
    readOnly: "Read only", keyFile: "SSH private key path", sshTrust: "SFTP verifies the host using your OpenSSH known_hosts file.",
    testConnection: "Test connection", saveConnection: "Save connection", testing: "Testing…", testPassed: "Connection succeeded.",
    disconnected: "Disconnected", mounting: "Connecting…", online: "Connected", offline: "Offline",
    paused: "Sync paused", attention: "Needs attention", failed: "Connection failed",
    connect: "Connect", disconnect: "Disconnect", openDrive: "Open in File Explorer", connecting: "Attaching your drive",
    mountingBody: "Harborleaf is reading the server folder and preparing the drive.",
    disconnectedTitle: "Ready to connect", disconnectedBody: "Connect to open this folder as a drive on this computer.",
    onlineTitle: "Your drive is ready", onlineBody: "Open the drive in File Explorer to work with your files.",
    offlineTitle: "The server is unreachable", offlineBody: "You can still open and save fully downloaded files. Changes wait here for the server.",
    pausedTitle: "Uploads are paused", pausedBody: "Your edits stay on this computer until you resume syncing.",
    blockedTitle: "Sync is paused for this server", blockedBody: "The server identity changed. Restore the original target before syncing.",
    uploadTitle: "Uploading changes", uploadBody: "Harborleaf is sending saved changes to the server.",
    conflictTitle: "Some files need your attention", conflictBody: "Review conflicts and check any stalled transfers below.",
    spaceNotice: "This computer is low on space. Free some disk space before downloading more files.",
    queued: "Waiting", retry: "Retry transfers", uploading: "Uploading", downloading: "Downloading", retrying: "Retrying", verify: "Verifying",
    connectionViews: "Connection views", overview: "Overview", conflicts: "Conflicts", noConflicts: "No files are in conflict.",
    pendingWork: "Locally pending work", transferProgress: "Transfer progress",
    shownConflicts: (shown, total) => `Showing ${shown} of ${total} conflicts. Resolve these to see more.`,
    errors: "Needs attention", storage: "Downloaded", transferTitle: "File transfers", noTransfers: "No files are waiting to transfer.",
    queuedTransfer: "Waiting to upload", download: "Download for offline use", unpin: "Stop keeping offline",
    offlineFiles: "Files available offline", noPins: "Choose a file or folder to keep on this computer.",
    pinsReady: (ready, total) => `${ready} of ${total} offline selections ready`,
    pinHint: "Use a file or folder path relative to the drive. Leave blank for the entire drive.",
    pinDescription: "Harborleaf downloads this selection and keeps it available offline.",
    unpinDescription: "The selection can be freed when Harborleaf needs space.",
    relativePath: "File or folder path", pauseSync: "Pause sync", resumeSync: "Resume sync",
    details: "Connection details", installedDrive: "Drive", notAssigned: "Assigned when connected",
    removeTitle: "Remove this connection?", removeBody: "The connection disappears from the sidebar. Previously downloaded data stays on this computer.",
    keepBoth: "Keep both", useLocal: "Use this computer’s version", replaceTitle: "Replace the server version?",
    compareImages: "Compare images", useRemote: "Use server version", decideLater: "Decide later",
    imageView: "View", sideBySide: "Side by side", imageOverlay: "50% overlay", pixelDifference: "Pixel differences",
    zoom: "Zoom both images", fitImage: "Fit to view", aiProvider: "AI provider", imageAsk: "Ask for a recommendation…",
    previousPage: "Previous page", nextPage: "Next page", pageNumber: "Page number",
    claudeModel: "Claude model", codexModel: "Codex model", cliDefault: "CLI default", claudeDefault: "Sonnet (default)",
    availableModels: "Available models", refreshModels: "Refresh list", customModel: "Enter a model ID…", cliEntry: "CLI entry point",
    catalogLoading: "Reading the model list from the CLI…", catalogCount: count => `${count} models reported by the CLI.`, catalogEmpty: "The CLI returned an empty model list.",
    catalog_cli_missing: "Could not locate the CLI entry point. Install the CLI or check PATH.",
    catalog_unavailable: "Could not read this CLI’s model list. Check its sign-in and version, or enter a model ID.",
    modelHint: "An empty ID uses Sonnet for Claude or the CLI default for Codex.",
    invalid_ai_settings: "Choose Claude or Codex and enter a model ID without spaces or a leading dash.",
    ai_settings_changed: "The AI settings changed. Reopen the review to confirm the provider and model.",
    askTextDraft: "Draft with AI…", proposedDraft: "AI proposal", copyDraft: "Use proposal in editor",
    textConsent: p => `Send both text versions to ${p}?`,
    textConsentBody: "Harborleaf checks both complete texts and sends differing passages with nearby context to the selected model. This can include the entire contents.", sendTexts: "Send text",
    text_ai_failed: "The model could not process these texts. Check its context window and sign-in, or continue editing here.",
    withAlpha: "Transparent pixels", opaque: "Opaque", fileModified: "File modified", captured: "Capture time (image metadata)",
    generated: "Creation time (image metadata)", unknownTime: "Unknown", imageUnknown: "Choose which version to keep.",
    compareUnavailable: "Pixel differences could not be aligned. Compare the two previews.",
    changedPixels: (n, total) => `${n} of ${total} pixels differ.`,
    changedRegion: (x, y, w, h) => `Changed area starts at (${x}, ${y}) and spans ${w} × ${h} pixels.`,
    sameImagePixels: "Pixels match. The original file bytes differ.", sameFileBytes: "The files match byte for byte.",
    previewLimit: "Previews are up to 768 px on the long edge. Pixel counts use the original resolution.",
    aiConsent: p => `Send the two previews to ${p}?`, aiConsentBody: "Harborleaf sends resized images with embedded metadata removed, pixel differences, and the listed time evidence. Details visible in the pictures can still be read.",
    sendPreviews: "Send previews", askingImageAI: "Waiting for a recommendation…", imageUndecided: "No recommendation. Choose the version to keep.",
    imageRecommendation: label => `Suggested choice: ${label}`, image_ai_missing: "Install and sign in to the selected provider’s command-line tool, then try again.",
    image_ai_failed: "The provider did not return a recommendation. You can still compare the images and choose.",
    image_unavailable: "Harborleaf could not decode the two images. Check that they are readable, static PNG or JPEG files and that enough memory is available.",
    fetchImages: "Download the images for comparison?", fetchImagesBody: size => `Up to ${size} may be read from the server to prepare the local previews.`,
    replaceBody: "Harborleaf uploads the chosen content to the original path. The separate local conflict copy stays available.",
    reviewMerge: "Review and merge text", saveMerge: "Use merged content", serverVersion: "Server version",
    localVersion: "This computer’s version", mergedDraft: "Merged draft", mergeHint: "Edit the draft before saving. Harborleaf checks both original versions again.",
    required: "Enter a connection name and server address.", drive_invalid: "Choose a drive letter from D to Z.",
    drive_taken: "That drive letter is already in use. Choose another letter or use automatic selection.",
    drive_unavailable: "No drive letter is available. Disconnect a drive and try again.",
    winfsp: "Install WinFsp with its Core feature, then try connecting again.",
    mount_failed: "Harborleaf could not attach the drive. Check the WinFsp installation and whether the drive letter is free.",
    mount_pending: "Harborleaf is still preparing the drive.",
    drive_busy: "Close the files open on this drive, then disconnect again.",
    port_invalid: "Enter a port from 1 to 65535, or leave the port blank.",
    path_invalid: "Enter a folder or file path using valid names.",
    webdav_url: "Enter a full HTTP or HTTPS WebDAV URL without embedded credentials.",
    host_invalid: "Enter a hostname or IP address. Use the separate port field.",
    key_path: "Enter an absolute path to the private key.",
    credential: "Harborleaf could not read or save the Windows-protected credential. Re-enter it and try again.",
    host_trust: "Verify the SFTP server’s host key and add it to your OpenSSH known_hosts file.",
    target_change: "Create a new connection to use a different server, folder or account.",
    disconnect_first: "Disconnect the drive before editing or removing this connection.",
    pending_remove: "This connection has pending changes or conflicts. Reconnect and finish syncing before removing it.",
    authentication: "Authentication failed. Check the account and password or SSH key.",
    permission_denied: "Access was denied. Check that your account can open the server folder.",
    directory: "The server folder could not be opened. Check the folder path.",
    network: "The server is unreachable. Check the address and connection.",
    needs_network: "The requested content has not finished downloading. Reconnect and try again.",
    not_connected: "Connect the drive and try again.", not_found: "The connection or file could not be found.",
    merge_text_only: "Text review requires two readable UTF-8 files without NUL characters.",
    conflict_changed: "One of the versions changed. Reopen the conflict and review it again.",
    operation_failed: "Harborleaf could not finish the operation. Check the connection and try again."
  },
  zh: {
    archive: "附件归档", archiveDirectory: "服务器归档目录", archiveSave: "保存目录",
    archiveRecover: "补回图库记录", archiveSource: "归档来源", archiveChoose: "选择来源文件夹…",
    archiveExplain: "每个备份在服务器上都有一条清单，记下文件名、原路径、体积和校验值。换机或重装后，可从清单补回本机图库记录，再按需预览文件。",
    archiveFolderHint: name => `选择这台电脑上的 ${name} 文件夹。`, archiveSearch: "搜索归档",
    archiveGallery: (count, size) => `图库已有 ${count} 条归档记录 · 文件合计 ${size}`, archiveLoading: "正在读取归档图库…",
    archiveEmpty: "备份通过核验后会逐条显示。", archiveNoMatches: "没有匹配的归档文件。",
    archivePreview: "预览", archiveRetrieving: "正在取回已核验的副本…", archivePreviewUnavailable: "暂无预览",
    archiveInspect: "预览候选", archiveBackup: "立即备份", archiveScanning: "正在查找候选文件…",
    archiveBackingUp: "正在备份，已归档的文件可以预览。", archiveRebuilding: "正在读取服务器归档清单…",
    archiveSaving: "正在保存归档目录…", archiveCandidates: (count, size) => `有 ${count} 项可备份 · 合计 ${size}`,
    archiveBackedUp: (added, unchanged, skipped) => `新归档 ${added} 项 · 未变化 ${unchanged} 项 · 跳过 ${skipped} 项`,
    archiveRecovered: (added, skipped) => `已从服务器清单补回 ${added} 条图库记录 · 跳过 ${skipped} 条`,
    archiveWeChatSwitch: "将微信备份切换到此处…", archiveWeChatSwitchTitle: "将微信备份切换到此处？",
    archiveWeChatSwitchBody: folder => `这台电脑今后的微信备份将保存到当前连接的服务器目录「${folder}」。已经归档的文件会保留在原处。`,
    archiveWeChatSwitchConfirm: "切换备份位置", archiveWeChatSwitching: "正在切换微信备份位置…",
    archiveWeChatSwitched: "这台电脑今后的微信备份将保存到此目录。",
    archive_invalid: "请检查归档目录和连接设置。", archive_failed: "归档操作未完成。",
    archive_checksum: "服务器副本或归档清单未通过核验。", archive_missing: "找不到归档文件或清单。",
    archive_preview_type: "此归档格式暂无桌面预览。", archive_preview_changed: "本机预览副本已修改并保留。",
    archive_conflict: "归档写入与服务器上的文件冲突。", archive_cancelled: "归档操作已取消。",
    archive_busy: "请等待当前归档操作结束。", archive_no_viewer: "没有可打开该文件的桌面应用。",
    archive_wechat_bound: "同一台电脑的微信附件每次只能备份到一个位置。请返回原备份位置，或将微信备份切换到此处。",
    archive_wechat_busy: "正在备份微信附件或切换备份位置。请等待当前操作结束后重试。",
    archive_wechat_binding: "Harborleaf 无法读取或保存这台电脑的微信备份位置。",
    unsupported: "此服务器无法安全提交归档文件。",
    connections: "连接", newConnection: "新建连接", editConnection: "编辑连接", loading: "正在读取连接…",
    dismiss: "关闭提示", settings: "设置", language: "语言", systemLanguage: "跟随系统", save: "保存", cancel: "取消", remove: "移除",
    emptyTitle: "连接服务器文件夹", emptyBody: "在资源管理器中打开服务器文件夹，提前下载需要的文件，断网时也能继续使用。",
    editorIntro: "填写你要使用的服务器文件夹信息。", name: "名称", protocol: "服务器类型",
    serviceURL: "服务网址", serverAddress: "服务器地址", port: "端口", serverFolder: "服务器上的文件夹",
    account: "账号", password: "密码", keyPassword: "私钥口令", clearPassword: "清除已保存的密码或口令",
    keepPassword: "留空则沿用已保存的值", targetNote: "如果要换用其他服务器、目录或账号，请新建一个连接。",
    advanced: "高级选项", driveLetter: "盘符", autoDrive: "自动选择", readOnly: "只读",
    keyFile: "SSH 私钥路径", sshTrust: "SFTP 使用本机 OpenSSH 的 known_hosts 文件核对服务器身份。",
    testConnection: "测试连接", saveConnection: "保存连接", testing: "正在测试…", testPassed: "连接测试成功。",
    disconnected: "未连接", mounting: "正在连接…", online: "已连接", offline: "离线",
    paused: "同步暂停", attention: "需要处理", failed: "连接失败",
    connect: "连接", disconnect: "断开", openDrive: "在资源管理器中打开", connecting: "正在准备盘符",
    mountingBody: "Harborleaf 正在读取服务器文件夹并准备盘符。",
    disconnectedTitle: "还没有连接", disconnectedBody: "连接后，这个文件夹会作为盘符出现在资源管理器中。",
    onlineTitle: "盘符已准备好", onlineBody: "可以在资源管理器中打开和使用文件。",
    offlineTitle: "现在连不上服务器", offlineBody: "已下载的文件仍可打开和保存。修改会留在本机，等待上传。",
    pausedTitle: "上传已暂停", pausedBody: "修改会保留在本机，直到你继续同步。",
    blockedTitle: "此服务器的同步已暂停", blockedBody: "服务器身份已改变。恢复原服务器后再同步。",
    uploadTitle: "正在上传修改", uploadBody: "Harborleaf 正在把本机保存的修改上传到服务器。",
    conflictTitle: "有文件需要你处理", conflictBody: "请检查下方的文件冲突和未完成的传输。",
    spaceNotice: "本机空间不足。请先腾出磁盘空间，再下载更多文件。",
    queued: "等待上传", retry: "重试传输", uploading: "正在上传", downloading: "正在下载", retrying: "等待重试", verify: "正在核对",
    connectionViews: "连接视图", overview: "概览", conflicts: "冲突", noConflicts: "没有文件冲突。",
    pendingWork: "本机待处理", transferProgress: "传输进度",
    shownConflicts: (shown, total) => `共 ${total} 项冲突，当前显示 ${shown} 项。处理后可查看其余冲突。`,
    errors: "需要处理", storage: "已下载的文件", transferTitle: "正在传输的文件", noTransfers: "没有等待传输的文件。",
    queuedTransfer: "等待上传", download: "下载供离线使用", unpin: "不再保留离线副本",
    offlineFiles: "断网也能用的文件", noPins: "选择需要保留在本机的文件或文件夹。",
    pinsReady: (ready, total) => `${total} 项离线保留中，${ready} 项已下载完成`,
    pinHint: "填写相对于盘符根目录的路径。留空时选择整个盘符。",
    pinDescription: "Harborleaf 会下载所选内容，并保留在本机供断网使用。",
    unpinDescription: "当本机空间不足时，Harborleaf 可以释放所选内容的已下载副本。",
    relativePath: "文件或文件夹路径", pauseSync: "暂停同步", resumeSync: "继续同步",
    details: "连接的详细信息", installedDrive: "盘符", notAssigned: "连接时分配",
    removeTitle: "移除此连接？", removeBody: "侧栏将不再显示此连接。已下载的数据仍保存在本机。",
    keepBoth: "保留两个版本", useLocal: "用本机版本", replaceTitle: "替换服务器上的版本？",
    compareImages: "比较两张图片", useRemote: "用服务器版本", decideLater: "稍后决定",
    imageView: "显示方式", sideBySide: "并排查看", imageOverlay: "半透明叠加", pixelDifference: "像素差异",
    zoom: "同步缩放", fitImage: "适应窗口", aiProvider: "AI 服务", imageAsk: "请 AI 给出建议…",
    previousPage: "上一页", nextPage: "下一页", pageNumber: "页码",
    claudeModel: "Claude 模型", codexModel: "Codex 模型", cliDefault: "命令行默认模型", claudeDefault: "Sonnet（默认）",
    availableModels: "可用模型", refreshModels: "刷新列表", customModel: "手动输入模型 ID…", cliEntry: "CLI 入口路径",
    catalogLoading: "正在读取 CLI 的模型列表…", catalogCount: count => `CLI 返回了 ${count} 个模型。`, catalogEmpty: "CLI 返回的模型列表为空。",
    catalog_cli_missing: "找不到 CLI 入口。请安装该命令行工具或检查 PATH。",
    catalog_unavailable: "未能读取该 CLI 的模型列表。请检查登录状态和版本，也可以手动输入模型 ID。",
    modelHint: "模型 ID 留空时，Claude 使用 Sonnet，Codex 使用命令行默认模型。",
    invalid_ai_settings: "请选择 Claude 或 Codex，并填写不含空格、不以短横线开头的模型 ID。",
    ai_settings_changed: "AI 设置已变更，请重新打开对照窗口并确认服务与模型。",
    askTextDraft: "让 AI 起草合并…", proposedDraft: "AI 合并草稿", copyDraft: "将草稿放入编辑区",
    textConsent: p => `将两份文本发送给 ${p}？`,
    textConsentBody: "Harborleaf 会核对两份完整文件，并把有差异的文字和邻近上下文发给所选模型。差异遍布全文时可能发送全部内容。", sendTexts: "发送文本",
    text_ai_failed: "模型未能处理这两份文本。可检查登录状态和模型上下文容量，也可继续手动编辑。",
    withAlpha: "含透明像素", opaque: "不透明", fileModified: "文件修改时间", captured: "拍摄时间（图片元数据）",
    generated: "创建时间（图片元数据）", unknownTime: "未知", imageUnknown: "请选择要保留的版本。",
    compareUnavailable: "未能对齐两张图片进行逐像素比较，可分别查看两边的预览。",
    changedPixels: (n, total) => `共 ${total} 个像素，其中 ${n} 个不同。`,
    changedRegion: (x, y, w, h) => `变化区域从 (${x}, ${y}) 开始，范围为 ${w} × ${h} 像素。`,
    sameImagePixels: "画面像素相同，两份原文件的字节有差异。", sameFileBytes: "两个文件的字节完全相同。",
    previewLimit: "预览图的长边最多为 768 像素。像素数量按原始分辨率计算。",
    aiConsent: p => `将两张预览图发送给 ${p}？`, aiConsentBody: "Harborleaf 会发送已移除嵌入元数据的缩略图、像素差异和列出的时间信息。图片中可见的细节也会一同发送。",
    sendPreviews: "发送预览图", askingImageAI: "正在等待建议…", imageUndecided: "证据不足，请自行选择要保留的版本。",
    imageRecommendation: label => `建议：${label}`, image_ai_missing: "请安装并登录所选 AI 服务的命令行工具，再重试。",
    image_ai_failed: "AI 没有返回建议，仍可比较图片并自行选择。", image_unavailable: "图片解码失败。请检查两份文件是否都是可读取的静态 PNG 或 JPEG，以及可用内存是否充足。",
    fetchImages: "下载图片来比较？", fetchImagesBody: size => `生成本地预览可能需要从服务器读取最多 ${size} 的文件。`,
    replaceBody: "Harborleaf 会把选定内容上传到原路径。本机的独立冲突副本仍可使用。",
    reviewMerge: "核对并合并文本", saveMerge: "使用合并后的内容", serverVersion: "服务器上的版本",
    localVersion: "这台电脑上的版本", mergedDraft: "合并稿", mergeHint: "保存前可以编辑合并稿。Harborleaf 会再次核对两个原版本。",
    required: "请填写连接名称和服务器地址。", drive_invalid: "请选择 D 到 Z 的盘符。",
    drive_taken: "此盘符已被占用。请选择其他盘符，或让 Harborleaf 自动选择。",
    drive_unavailable: "目前没有可用盘符。请断开一个盘符后重试。",
    winfsp: "请先安装 WinFsp 的 Core 组件，再连接服务器。",
    mount_failed: "Harborleaf 无法挂载盘符。请检查 WinFsp 是否已安装、盘符是否空闲。",
    mount_pending: "Harborleaf 仍在准备盘符。",
    drive_busy: "请先关闭此盘符上打开的文件，再断开连接。",
    port_invalid: "端口应为 1 到 65535，或留空使用默认值。",
    path_invalid: "请填写有效的文件或文件夹路径。",
    webdav_url: "请输入完整的 HTTP 或 HTTPS WebDAV 网址，账号和密码请另行填写。",
    host_invalid: "请输入主机名或 IP 地址，并在端口栏填写端口。",
    key_path: "请输入私钥文件的绝对路径。",
    credential: "Harborleaf 无法读取或保存由 Windows 保护的凭据。请重新输入后重试。",
    host_trust: "请核实 SFTP 服务器的主机密钥，并添加到 OpenSSH 的 known_hosts 文件。",
    target_change: "如果要换用其他服务器、目录或账号，请新建一个连接。",
    disconnect_first: "请先断开盘符，再编辑或移除此连接。",
    pending_remove: "此连接还有待上传的修改或冲突。请重新连接并完成同步后再移除。",
    authentication: "身份验证失败。请检查账号、密码或 SSH 密钥。",
    permission_denied: "访问被拒绝。请检查账号是否有权打开此文件夹。",
    directory: "无法打开服务器文件夹。请检查文件夹路径。",
    network: "无法访问服务器。请检查地址和网络连接。",
    needs_network: "所需内容尚未完整下载。请联网后重试。",
    not_connected: "请先连接盘符。", not_found: "找不到连接或文件。",
    merge_text_only: "文本合并需要两份可读取且没有空字节的 UTF-8 文本。",
    conflict_changed: "其中一个版本已经改变。请重新打开并核对这两份文件。",
    operation_failed: "Harborleaf 无法完成此操作，请检查连接后重试。"
  }
};

const paths = {
  plus: "M12 5v14M5 12h14", close: "m6 6 12 12M18 6 6 18",
  server: "M5 5h14a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V7a2 2 0 0 1 2-2Zm-2 7h18m-14-4h.01M7 16h.01m4-8h6m-6 8h6",
  folder: "M3 7a2 2 0 0 1 2-2h4l2 3h8a2 2 0 0 1 2 2v7a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2Z",
  settings: "M12 8a4 4 0 1 0 0 8 4 4 0 0 0 0-8Zm0-5v2m0 14v2m9-9h-2M5 12H3m15.4-6.4L17 7m-10 10-1.4 1.4m0-12.8L7 7m10 10 1.4 1.4",
  check: "m5 12 4 4L19 6", pause: "M9 5v14m6-14v14",
  offline: "m4 4 16 16M2 9a15.5 15.5 0 0 1 4.4-2.7m3.7-1A15 15 0 0 1 22 9M6 13a9.4 9.4 0 0 1 4.7-2.3m5.8 1.2L18 13m-9 3a5 5 0 0 1 6 0m-3 4h.01",
  upload: "M12 16V4m-5 5 5-5 5 5M4 16v4h16v-4",
  download: "M12 4v12m-5-5 5 5 5-5M4 17v3h16v-3",
  files: "M8 3h7l4 4v12a2 2 0 0 1-2 2H8a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2Zm6 0v5h5M9 12h6m-6 4h7",
  alert: "M10.3 4a2 2 0 0 1 3.4 0l7.6 13a2 2 0 0 1-1.7 3H4.4a2 2 0 0 1-1.7-3Zm1.7 5v4m0 3h.01"
};
const $ = id => document.getElementById(id);
let language = navigator.language.toLowerCase().startsWith("zh") ? "zh" : "en";
let state = { connections: [], language: "system", version: "" };
let selected = "", busy = false, editing = null, pinAction = "pin", mergeReview = null;
let selectedView = "overview";
let detailKey = "", sidebarKey = "", requests = 0, ready = false;
let transferView;
const archiveViews = new Map();
const archiveSources = {wechat: ["WeChat", "xwechat_files"], whatsapp: ["WhatsApp", "Media"], codex: ["Codex", ".codex"], claudeCode: ["Claude Code", ".claude"]};
const archivePageSize = 200;

const t = (key, ...args) => {
  const value = words[language][key] ?? words.en[key] ?? words[language].operation_failed;
  return typeof value === "function" ? value(...args) : value;
};

function element(tag, classes = "", text = "") {
  const node = document.createElement(tag);
  if (classes) node.className = classes;
  if (text) node.textContent = text;
  return node;
}

function icon(name) {
  const ns = "http://www.w3.org/2000/svg";
  const svg = document.createElementNS(ns, "svg");
  svg.setAttribute("class", "icon");
  svg.setAttribute("viewBox", "0 0 24 24");
  svg.setAttribute("aria-hidden", "true");
  svg.setAttribute("fill", "none");
  svg.setAttribute("stroke", "currentColor");
  svg.setAttribute("stroke-width", "1.7");
  svg.setAttribute("stroke-linecap", "round");
  svg.setAttribute("stroke-linejoin", "round");
  const path = document.createElementNS(ns, "path");
  path.setAttribute("d", paths[name]);
  svg.append(path);
  return svg;
}

function tile(name, tone) {
  const box = element("div", `tile ${tone}`);
  box.append(icon(name));
  return box;
}

function button(label, className, handler, symbol, key = label) {
  const node = element("button", className);
  node.type = "button";
  node.dataset.key = key;
  if (symbol) node.append(icon(symbol));
  node.append(t(label));
  node.addEventListener("click", handler);
  return node;
}

function translate() {
  document.documentElement.lang = language === "zh" ? "zh-CN" : "en";
  for (const node of document.querySelectorAll("[data-copy]")) node.textContent = t(node.dataset.copy);
  for (const node of document.querySelectorAll("[data-label]")) {
    node.setAttribute("aria-label", t(node.dataset.label));
    if (node instanceof HTMLButtonElement) node.title = t(node.dataset.label);
  }
  $("settings").replaceChildren(icon("settings"), t("settings"));
  for (const node of document.querySelectorAll("[data-model-input]")) node.placeholder = t(node.name === "claudeModel" ? "claudeDefault" : "cliDefault");
}

function selectedAI() {
  const ai = state.ai || {};
  const provider = ai.provider || "codex";
  const model = (provider === "claude" ? ai.claudeModel : ai.codexModel) || "";
  const name = provider === "claude" ? "Claude" : "Codex";
  return {provider, model, label: `${name} · ${model || t(provider === "claude" ? "claudeDefault" : "cliDefault")}`};
}

async function api(action, data = {}, signal) {
  const merge = action === "merge" ? data.merge : null;
  const headers = merge ? {
    "Content-Type": "text/plain; charset=utf-8", "X-Harborleaf-Connection": data.id,
    "X-Harborleaf-Operation": data.operationID, "X-Harborleaf-Server-Hash": merge.serverSHA256,
    "X-Harborleaf-Local-Hash": merge.localSHA256
  } : {"Content-Type": "application/json"};
  const response = await fetch(merge ? "api/merge" : "api", {
    method: "POST", headers, body: merge ? merge.text : JSON.stringify({action, ...data}),
    signal, mode: "same-origin", credentials: "omit", redirect: "error"
  });
  const result = await response.json();
  if (!response.ok) throw new Error(result.error || "operation_failed");
  return result;
}

function announce(key, error = false) {
  $("message").hidden = !key;
  $("message").classList.toggle("error", error);
  $("message-text").textContent = key ? t(key) : "";
}

async function refresh() {
  const sequence = ++requests;
  const next = await api("state", {id: selected, view: selectedView});
  if (sequence !== requests) return;
  state = next;
  const preferred = state.language === "system" ? (navigator.language.toLowerCase().startsWith("zh") ? "zh" : "en") : state.language;
  if (!ready || language !== preferred) {
    language = preferred;
    translate();
  }
  ready = true;
  const current = state.connections.find(c => c.id === selected);
  if (!current) selected = state.connections[0]?.id || "";
  if (!current || (!current.status && selectedView === "conflicts") || (current.readOnly && selectedView === "archive")) selectedView = "overview";
  render();
}

async function run(action, data, success, report = error => announce(error.message, true), refreshAfter = true) {
  if (busy) return;
  busy = true;
  ++requests;
  $("detail").setAttribute("aria-busy", "true");
  try {
    const response = await api(action, data);
    if (success) success(response);
  } catch (error) {
    report(error);
  } finally {
    if (refreshAfter) {
      try { await refresh(); } catch { announce("operation_failed", true); }
    }
    busy = false;
    $("detail").setAttribute("aria-busy", "false");
  }
}

async function poll() {
  if (!busy) {
    try { await refresh(); } catch {
      if (!ready) announce("operation_failed", true);
    } finally {
      $("detail").setAttribute("aria-busy", "false");
    }
  }
  const archive = archiveViews.get(selected);
  if (selectedView === "archive" && (archive?.write === "backup" || archive?.write === "rebuild" || archive?.loadingError)) {
    void refreshArchive(selected, true);
  }
  setTimeout(poll, 2000);
}

function select(id) {
  selected = id;
  selectedView = "overview";
  $("message").hidden = true;
  document.querySelector(".main").scrollTop = 0;
  render();
  if (!busy) void refresh().catch(() => {});
}

function protocolName(connection) {
  return connection.protocol === "webdav" ? "WebDAV" : connection.protocol.toUpperCase();
}

function appearance(connection) {
  const s = connection.status;
  if (connection.failure) return ["failed", "red", "alert"];
  if (connection.mounting) return ["mounting", "neutral", "server"];
  if (!connection.drivePath) return ["disconnected", "neutral", "server"];
  if (s?.identityBlocked || s?.conflicts || s?.errors) return ["attention", "amber", "alert"];
  if (s?.paused) return ["paused", "amber", "pause"];
  if (s && !s.online) return ["offline", "neutral", "offline"];
  return ["online", "teal", s?.uploading ? "upload" : "check"];
}

function render() {
  const side = state.connections.map(c => [c.id, c.name, c.protocol, appearance(c)[0], c.status?.conflicts]);
  const newSidebarKey = JSON.stringify([language, selected, side]);
  if (newSidebarKey !== sidebarKey) {
    sidebarKey = newSidebarKey;
    const focused = document.activeElement.dataset.connection;
    const scroll = $("connections").scrollTop;
    $("connections").replaceChildren(...state.connections.map(c => {
      const [label, tone] = appearance(c);
      const row = element("button", "connection");
      row.type = "button";
      row.dataset.connection = c.id;
      row.title = c.name;
      row.setAttribute("aria-current", c.id === selected ? "true" : "false");
      const copy = element("span", "connection-copy");
      copy.append(element("strong", "", c.name), element("small", "", protocolName(c) + " · " + t(label)));
      row.append(element("span", "connection-dot " + tone), copy);
      if (c.status?.conflicts) {
        const count = element("span", "connection-count", String(c.status.conflicts));
        count.setAttribute("aria-label", t("conflicts") + " " + c.status.conflicts);
        row.append(count);
      }
      row.addEventListener("click", () => select(c.id));
      return row;
    }));
    $("connections").scrollTop = scroll;
    if (focused) Array.from($("connections").children).find(row => row.dataset.connection === focused)?.focus();
  }
  const connection = state.connections.find(c => c.id === selected);
  const {status: s, ...profile} = connection || {};
  const detail = selectedView === "archive" && connection ?
    [connection.id, connection.name, connection.protocol, connection.address, connection.port, connection.folder,
     connection.readOnly, connection.drivePath, connection.mounting, s?.paused, s?.conflicts] :
    [profile, s && [s.online, s.paused, s.identityBlocked, s.outOfSpace, !!s.uploading, s.conflicts, !!s.errors, s.pinTotal, s.pinReady]];
  const nextDetailKey = JSON.stringify([language, selectedView, detail]);
  if (nextDetailKey === detailKey) {
    if (s && selectedView === "overview") updateMetrics(s);
    if (s && selectedView !== "archive") transfers(connection, selectedView === "conflicts");
    return;
  }
  detailKey = nextDetailKey;
  const activeKey = $("detail").contains(document.activeElement) ? document.activeElement.dataset.key : null;
  const expanded = $("connection-info")?.open;
  $("detail").replaceChildren();
  if (!s || selectedView === "archive") transferView = undefined;
  if (!connection) {
    const empty = element("section", "empty");
    const image = element("img"); image.src = "icon.png"; image.alt = "";
    empty.append(image, element("h1", "", t("emptyTitle")), element("p", "", t("emptyBody")),
                 button("newConnection", "primary", () => openEditor(null), "plus"));
    $("detail").append(empty);
  } else {
    const [label, tone, symbol] = appearance(connection);
    const title = element("header", "title");
    const copy = element("div", "title-copy");
    const address = connection.address + (connection.port ? ` · ${connection.port}` : "");
    const meta = [protocolName(connection), address, connection.folder, connection.drivePath].filter(Boolean);
    copy.append(element("h1", "", connection.name), element("p", "", meta.join(" · ")));
    title.append(copy, connectionActions(connection));
    $("detail").append(title);
    if (connection.status || !connection.readOnly) $("detail").append(detailViews(connection));
    if (selectedView === "archive" && !connection.readOnly) {
      $("detail").append(archivePanel(connection));
    } else if (selectedView === "conflicts" && connection.status) {
      $("detail").append(transfers(connection, true));
    } else {
      $("detail").append(statusCard(connection, label, tone, symbol));
      if (connection.status) {
        if (connection.status.outOfSpace) $("detail").append(element("div", "notice", t("spaceNotice")));
        $("detail").append(metrics(connection.status), transfers(connection), offlineFiles(connection));
      }
      $("detail").append(connectionInfo(connection, expanded));
    }
  }
  if (activeKey) Array.from($("detail").querySelectorAll("[data-key]")).find(node => node.dataset.key === activeKey)?.focus({preventScroll: true});
}

function detailViews(connection) {
  const views = element("nav", "detail-views");
  views.setAttribute("aria-label", t("connectionViews"));
  const tabs = ["overview"];
  if (connection.status) tabs.push("conflicts");
  if (!connection.readOnly) tabs.push("archive");
  for (const view of tabs) {
    const tab = button(view, "", () => {
      selectedView = view;
      render();
      if (view !== "archive" && !busy) void refresh().catch(() => {});
    });
    tab.setAttribute("aria-pressed", String(selectedView === view));
    if (view === "conflicts" && connection.status.conflicts) {
      tab.append(element("span", "connection-count", String(connection.status.conflicts)));
    }
    views.append(tab);
  }
  return views;
}

async function refreshArchive(id, conditional = false) {
  const model = archiveViews.get(id);
  if (!model || model.write === "configure") return;
  if (model.loading) {
    if (!conditional) model.refreshPending = true;
    return;
  }
  model.refreshPending = false;
  model.loading = true;
  const {query, offset} = model;
  let repaint = !conditional;
  try {
    const revision = conditional ? model.data?.revision : undefined;
    const data = await api("archive", {id, archive: {action: "gallery", query, offset, revision}});
    if (query === model.query && offset === model.offset && model.write !== "configure" && !model.refreshPending) {
      repaint ||= !data.notModified || !!model.loadingError;
      if (!data.notModified) {
        if (!model.data || model.data.directory !== data.directory) model.directory = data.directory;
        model.offset = data.offset;
        model.data = data;
      }
      model.loadingError = "";
    }
  } catch (error) {
    repaint ||= model.loadingError !== error.message;
    model.loadingError = error.message;
  } finally {
    model.loading = false;
    if (repaint) model.paint();
    if (model.refreshPending && selected === id && selectedView === "archive") {
      model.refreshPending = false;
      void refreshArchive(id);
    }
  }
}

function archivePanel(connection) {
  const id = connection.id;
  if (!archiveViews.has(id)) {
    archiveViews.set(id, {directory: "", query: "", offset: 0, source: "wechat", folder: "", data: null,
                          write: "", preview: "", choosing: false, loading: false, loadingError: ""});
  }
  const model = archiveViews.get(id);
  const panel = element("section", "surface archive-panel");
  const controls = element("div", "archive-controls");
  const status = element("p", "archive-status"), previewStatus = element("p", "archive-status");
  status.setAttribute("role", "status");
  previewStatus.setAttribute("role", "status");

  async function change(action, fields = {}) {
    if (model.write) return;
    model.write = action;
    model.error = "";
    model.notice = null;
    model.retryWeChatSwitch = false;
    model.paint();
    try {
      const result = await api("archive", {id, archive: {action, ...fields}});
      if (action === "configure") {
        model.directory = result.directory;
        model.data = result;
        model.offset = 0;
        model.loadingError = "";
      } else if (action === "backup") {
        model.notice = ["archiveBackedUp", result.added, result.unchanged, result.skipped];
      } else if (action === "rebuild") {
        model.notice = ["archiveRecovered", result.added, result.skipped];
      } else if (action === "inspect") {
        model.notice = ["archiveCandidates", result.count, bytes(result.bytes)];
      } else if (action === "wechatSwitch") {
        model.notice = ["archiveWeChatSwitched"];
      }
    } catch (error) {
      model.error = error.message;
      model.retryWeChatSwitch = action === "wechatSwitch" && error.message === "archive_wechat_busy";
    } finally {
      model.write = "";
      model.paint();
      void refreshArchive(id);
    }
  }

  async function choose() {
    if (model.choosing) return;
    model.choosing = true;
    model.error = "";
    model.paint();
    try {
      const result = await api("archive", {id, archive: {action: "chooseFolder"}});
      if (result.folder) model.folder = result.folder;
    } catch (error) {
      model.error = error.message;
    } finally {
      model.choosing = false;
      model.paint();
    }
  }

  async function preview(entry) {
    if (model.preview) return;
    model.preview = entry.id;
    model.previewError = "";
    model.paint();
    try {
      await api("archive", {id, archive: {action: "preview", id: entry.id}});
    } catch (error) {
      model.previewError = error.message;
    } finally {
      model.preview = "";
      model.paint();
    }
  }

  const directory = element("input");
  directory.setAttribute("aria-label", t("archiveDirectory"));
  directory.placeholder = t("archiveDirectory");
  directory.addEventListener("input", () => {
    model.directory = directory.value;
    model.paint();
  });
  const save = button("archiveSave", "secondary", () => change("configure", {directory: model.directory.trim()}));
  const recover = button("archiveRecover", "secondary", () => change("rebuild"));
  const destinationRow = element("div", "button-group archive-destination");
  destinationRow.append(directory, save, recover);
  const source = element("select");
  source.setAttribute("aria-label", t("archiveSource"));
  for (const [key, [name]] of Object.entries(archiveSources)) {
    const option = element("option", "", name);
    option.value = key;
    source.append(option);
  }
  source.value = model.source;
  source.addEventListener("change", () => {
    model.source = source.value;
    model.folder = "";
    if (model.error === "archive_wechat_bound" || model.error === "archive_wechat_busy") model.error = "";
    model.retryWeChatSwitch = false;
    model.paint();
  });
  const browse = button("archiveChoose", "secondary", choose, "folder");
  const inspect = button("archiveInspect", "secondary", () => change("inspect", {source: model.source, folder: model.folder}));
  const backup = button("archiveBackup", "primary", () => change("backup", {source: model.source, folder: model.folder}), "upload");
  const sourceRow = element("div", "button-group");
  sourceRow.append(source, browse, inspect, backup);
  const folder = element("p", "archive-hint");
  const switchWeChat = button("archiveWeChatSwitch", "secondary", async () => {
    const directory = model.data.directory;
    if (await confirm("archiveWeChatSwitchTitle", "archiveWeChatSwitchBody", "archiveWeChatSwitchConfirm", {bodyArgs: [directory]})) {
      await change("wechatSwitch", {directory});
    }
  });
  const switchRow = element("div", "button-group");
  switchRow.append(switchWeChat);
  controls.append(destinationRow, element("p", "archive-hint", t("archiveExplain")), sourceRow, folder, status, switchRow, previewStatus);

  const heading = element("h2", "section-title");
  const search = element("input");
  search.type = "search";
  search.value = model.query;
  search.setAttribute("aria-label", t("archiveSearch"));
  search.placeholder = t("archiveSearch");
  let searchTimer;
  search.addEventListener("input", () => {
    model.query = search.value;
    model.offset = 0;
    clearTimeout(searchTimer);
    searchTimer = setTimeout(() => refreshArchive(id), 160);
  });
  const previous = button("previousPage", "quiet", () => { model.offset -= archivePageSize; void refreshArchive(id); });
  const next = button("nextPage", "quiet", () => { model.offset += archivePageSize; void refreshArchive(id); });
  const toolbar = element("div", "section-bar archive-toolbar");
  const tools = element("div", "button-group");
  tools.append(search, previous, next);
  toolbar.append(heading, tools);
  const files = element("ul", "list archive-files");
  panel.append(controls, toolbar, files);

  let rendered = "";
  model.paint = () => {
    if (directory.value !== model.directory) directory.value = model.directory;
    const data = model.data;
    const saved = !!data && model.directory.trim() === data.directory;
    const idle = !model.write && !model.choosing;
    directory.disabled = !idle;
    save.disabled = !idle || !!model.preview || saved || !model.directory.trim();
    recover.disabled = !idle || !saved;
    source.disabled = !idle;
    browse.disabled = !idle;
    inspect.disabled = backup.disabled = !idle || !saved || !model.folder;
    folder.textContent = model.folder || t("archiveFolderHint", archiveSources[model.source][1]);
    switchRow.hidden = model.source !== "wechat" || (model.error !== "archive_wechat_bound" && !model.retryWeChatSwitch);
    switchWeChat.disabled = !idle || !saved;
    const progress = {backup: "archiveBackingUp", rebuild: "archiveRebuilding", inspect: "archiveScanning",
                      configure: "archiveSaving", wechatSwitch: "archiveWeChatSwitching"};
    const message = model.error || model.loadingError || progress[model.write];
    status.textContent = message ? t(message) : model.notice ? t(...model.notice) : "";
    previewStatus.textContent = model.previewError ? t(model.previewError) : model.preview ? t("archiveRetrieving") : "";
    heading.textContent = data ? t("archiveGallery", data.count, bytes(data.bytes)) : t("archiveLoading");
    previous.hidden = next.hidden = !(data?.matching > archivePageSize);
    previous.disabled = model.loading || !model.offset;
    next.disabled = model.loading || !(model.offset + archivePageSize < data?.matching);
    const entries = data?.entries || [];
    const key = JSON.stringify([entries, model.query && !entries.length, !!data]);
    if (rendered !== key) {
      rendered = key;
      const focused = files.contains(document.activeElement) && document.activeElement.dataset.archivePreview;
      files.replaceChildren(...entries.map(entry => {
        const row = element("li", "transfer archive-file");
        const info = element("div", "transfer-content");
        const filename = element("strong", "", entry.name);
        filename.title = entry.path;
        info.append(filename, element("p", "", entry.path), element("small", "", `${archiveSources[entry.source][0]} · ${bytes(entry.bytes)}`));
        row.append(info);
        if (entry.previewable) {
          const open = button("archivePreview", "secondary", () => preview(entry));
          open.dataset.archivePreview = entry.id;
          open.setAttribute("aria-label", `${t("archivePreview")} ${entry.name}`);
          row.append(open);
        } else {
          row.append(element("small", "archive-hint", t("archivePreviewUnavailable")));
        }
        return row;
      }));
      if (data && !entries.length) files.append(element("li", "empty-list", t(model.query ? "archiveNoMatches" : "archiveEmpty")));
      if (focused) Array.from(files.querySelectorAll("[data-archive-preview]"))
        .find(open => open.dataset.archivePreview === focused)?.focus({preventScroll: true});
    }
    for (const open of files.querySelectorAll("[data-archive-preview]")) open.disabled = !saved || !!model.preview || model.write === "configure";
  };
  model.paint();
  queueMicrotask(() => refreshArchive(id));
  return panel;
}

function connectionActions(connection) {
  const id = connection.id, status = connection.status;
  const actions = element("div", "button-group title-actions");
  if (connection.drivePath) {
    if (status) {
      actions.append(button(status.paused ? "resumeSync" : "pauseSync", "quiet",
        () => act(status.paused ? "resume" : "pause", id), status.paused ? null : "pause"));
    }
    actions.append(button("disconnect", "secondary", () => act("disconnect", id)),
                   button("openDrive", "primary", () => act("open", id), "folder"));
  } else if (!connection.mounting) {
    actions.append(button("connect", "primary", () => act("connect", id), "folder"));
  }
  return actions;
}

function statusCard(connection, label, tone, symbol) {
  const status = connection.status;
  let heading = "onlineTitle", body = "onlineBody";
  if (label === "mounting") [heading, body] = ["connecting", "mountingBody"];
  else if (label === "failed") [heading, body] = ["failed", connection.failure];
  else if (label === "disconnected") [heading, body] = ["disconnectedTitle", "disconnectedBody"];
  else if (status?.identityBlocked) [heading, body] = ["blockedTitle", "blockedBody"];
  else if (label === "attention") [heading, body] = ["conflictTitle", "conflictBody"];
  else if (label === "paused") [heading, body] = ["pausedTitle", "pausedBody"];
  else if (label === "offline") [heading, body] = ["offlineTitle", "offlineBody"];
  else if (status?.uploading) [heading, body] = ["uploadTitle", "uploadBody"];
  const card = element("section", `status-card ${tone}`);
  const copy = element("div", "status-copy"), content = element("div");
  content.append(element("h2", "", t(heading)), element("p", "", t(body)));
  copy.append(tile(symbol, tone), content);
  card.append(copy);
  return card;
}

function bytes(value) {
  if (!value) return "0 B";
  const units = ["B", "KB", "MB", "GB", "TB"];
  const unit = Math.min(units.length - 1, Math.floor(Math.log(value) / Math.log(1024)));
  return `${byteFormats[language].format(value / 1024 ** unit)} ${units[unit]}`;
}

const byteFormats = Object.fromEntries(["en", "zh"].map(lang => [lang, new Intl.NumberFormat(lang, {maximumFractionDigits: 1})]));

function metricValues(s) {
  const downloads = (s.transfers || []).filter(op => op.state === "downloading").length;
  return [["queued", s.queued + s.retrying], ["errors", s.errors + s.conflicts], ["storage", bytes(s.bytesUsed)],
          ["uploading", s.uploading], ["downloading", downloads], ["verify", s.verifying]];
}

function updateMetrics(s) {
  const values = metricValues(s);
  $("detail").querySelectorAll(".metrics dd").forEach((value, index) => {
    const text = String(values[index][1]);
    if (value.textContent !== text) value.textContent = text;
  });
}

function metrics(s) {
  const groups = element("div", "metrics");
  const values = metricValues(s);
  for (const [heading, entries] of [["pendingWork", values.slice(0, 3)], ["transferProgress", values.slice(3)]]) {
    const group = element("section", "surface metric-group");
    const list = element("dl");
    for (const [key, value] of entries) {
      const item = element("div");
      item.append(element("dt", "", t(key)), element("dd", "", String(value)));
      list.append(item);
    }
    group.append(element("h2", "", t(heading)), list);
    groups.append(group);
  }
  return groups;
}

function section(label, action) {
  const result = element("section", "surface detail-section");
  const header = element("div", "section-bar");
  header.append(element("h2", "section-title", t(label)));
  if (action) header.append(action);
  result.append(header);
  return result;
}

function transfers(connection, conflictsOnly = false) {
  const s = connection.status;
  const canRetry = !conflictsOnly && (s.retrying || s.errors);
  const operations = (s.transfers || []).filter(op => !conflictsOnly || op.state === "conflict");
  const key = JSON.stringify([language, connection.id, connection.readOnly, s.identityBlocked, !!canRetry,
    conflictsOnly ? s.conflicts : null, operations], (field, value) => field === "bytes" ? undefined : value);
  if (transferView?.key === key) {
    for (const [index, [progress, label]] of transferView.progress) {
      const op = operations[index];
      if (progress.value === op.bytes) continue;
      progress.value = op.bytes;
      label.textContent = `${bytes(progress.value)} / ${bytes(op.total)}`;
    }
    return transferView.node;
  }
  const result = section(conflictsOnly ? "conflicts" : "transferTitle",
    canRetry && button("retry", "quiet", () => act("retry", connection.id)));
  const previous = transferView?.node;
  const progressRows = new Map();
  transferView = {node: result, key, progress: progressRows};
  if (previous?.isConnected) {
    const focused = previous.contains(document.activeElement) && document.activeElement.dataset.key;
    previous.replaceWith(result);
    if (focused) queueMicrotask(() => Array.from(result.querySelectorAll("[data-key]"))
      .find(node => node.dataset.key === focused)?.focus({preventScroll: true}));
  }
  if (conflictsOnly && operations.length < s.conflicts) {
    result.append(element("p", "empty-list", t("shownConflicts", operations.length, s.conflicts)));
  }
  if (!operations.length) {
    if (!conflictsOnly || !s.conflicts) {
      result.append(element("p", "empty-list", t(conflictsOnly ? "noConflicts" : "noTransfers")));
    }
    return result;
  }
  const list = element("ul", "list");
  for (const [index, op] of operations.entries()) {
    const row = element("li", "transfer"), copy = element("div", "transfer-content");
    const name = op.path || op.dest;
    copy.append(element("p", "", name));
    if ((op.state === "uploading" || op.state === "downloading") && op.total > 0) {
      const progress = element("progress");
      progress.max = op.total;
      progress.value = op.bytes;
      progress.setAttribute("aria-label", `${t(op.state)} ${name}`);
      const label = element("small", "", `${bytes(progress.value)} / ${bytes(op.total)}`);
      progressRows.set(index, [progress, label]);
      copy.append(progress, label);
    }
    if (op.state === "conflict") {
      const actions = element("div", "button-group conflict-actions");
      const resolve = resolution => act("resolve", connection.id, {operationID: op.id, resolution});
      const keepBoth = button("keepBoth", "secondary", () => resolve("keepBoth"), null, `both-${op.id}`);
      const useLocal = button("useLocal", "quiet", async () => {
        if (await confirm("replaceTitle", "replaceBody", "useLocal")) resolve("keepLocal");
      }, null, `local-${op.id}`);
      actions.append(keepBoth, useLocal);
      if (op.conflictCopy && op.conflictOriginal && !op.conflictOriginal.isDirectory) {
        if (/\.(png|jpe?g)$/i.test(op.conflictOriginal.path) && !op.conflictCopy.isDirectory) {
          keepBoth.disabled = Boolean(connection.readOnly);
          useLocal.disabled = Boolean(connection.readOnly || connection.status?.identityBlocked || !op.conflictCopy.complete);
          actions.prepend(button("compareImages", "secondary", () => openImageReview(connection, op), null, `images-${op.id}`));
        } else {
          actions.append(button("reviewMerge", "quiet", () => openMerge(connection, op), null, `merge-${op.id}`));
        }
      }
      copy.append(actions);
    }
    const info = {queued: ["queuedTransfer", "neutral"], uploading: ["uploading", "teal"], downloading: ["downloading", "teal"], retry: ["retrying", "neutral"],
                  verify: ["verify", "neutral"], conflict: ["attention", "amber"], error: ["errors", "red"]};
    const [label, tone] = info[op.state] ?? ["queuedTransfer", "neutral"];
    row.append(icon(op.isDirectory ? "folder" : "files"), copy, element("span", `pill ${tone}`, t(label)));
    list.append(row);
  }
  result.append(list);
  return result;
}

function offlineFiles(connection) {
  const s = connection.status;
  const result = section("offlineFiles");
  const card = element("div", "offline-card");
  const copy = element("div", "offline-copy"), words = element("div");
  words.append(element("p", "", s.pinTotal ? t("pinsReady", s.pinReady, s.pinTotal) : t("noPins")));
  copy.append(icon("download"), words);
  const options = element("div", "button-group");
  options.append(button("download", "secondary", () => openPin("pin", connection.id)));
  if (s.pinTotal) options.append(button("unpin", "quiet", () => openPin("unpin", connection.id)));
  card.append(copy, options);
  result.append(card);
  return result;
}

function connectionInfo(connection, expanded) {
  const info = element("details", "surface connection-info");
  info.id = "connection-info";
  info.open = Boolean(expanded);
  info.append(element("summary", "", t("details")));
  const properties = element("dl");
  for (const [key, value] of [["serverFolder", connection.folder || "/"], ["account", connection.user || "—"],
    ["installedDrive", connection.drivePath || (connection.drive ? connection.drive + ":" : t("notAssigned"))]]) {
    properties.append(element("dt", "", t(key)), element("dd", "", value));
  }
  if (connection.readOnly) properties.append(element("dt", "", t("readOnly")), element("dd", "", "✓"));
  info.append(properties);
  if (!connection.drivePath && !connection.mounting) {
    const actions = element("div", "button-group");
    actions.append(button("editConnection", "secondary", () => openEditor(connection)),
      button("remove", "quiet danger", async () => {
        if (await confirm("removeTitle", "removeBody", "remove")) act("remove", connection.id);
      }));
    info.append(actions);
  }
  return info;
}

function act(action, id, extra = {}) {
  if (busy) return;
  announce(action === "connect" ? "mounting" : "");
  return run(action, {id, ...extra}, () => announce(""));
}

const editor = $("editor-form").elements;
function updateEditor() {
  const protocol = editor.protocol.value;
  const webdav = protocol === "webdav", sftp = protocol === "sftp";
  $("port-field").hidden = webdav;
  $("sftp-key").hidden = $("ssh-trust").hidden = !sftp;
  $("address-label").textContent = t(webdav ? "serviceURL" : "serverAddress");
  $("password-label").textContent = t(sftp && editor.keyFile.value.trim() ? "keyPassword" : "password");
  editor.address.placeholder = webdav ? "https://example.com/dav/" : "server.example.com";
  editor.port.placeholder = sftp ? "22" : "21";
}

function openEditor(c) {
  if (busy) return;
  editing = c;
  $("editor-form").reset();
  $("editor-title").textContent = t(c ? "editConnection" : "newConnection");
  $("drives").replaceChildren(new Option(t("autoDrive"), ""));
  for (let code = 68; code <= 90; code++) {
    const drive = String.fromCharCode(code);
    $("drives").append(new Option(drive + ":", drive));
  }
  editor.protocol.value = c?.protocol || "webdav";
  for (const radios of editor.protocol) radios.disabled = Boolean(c);
  for (const name of ["name", "address", "folder", "user", "keyFile", "drive", "port"]) editor[name].value = c?.[name] || "";
  for (const name of ["address", "folder", "user", "port"]) editor[name].readOnly = Boolean(c);
  editor.readOnly.checked = Boolean(c?.readOnly);
  editor.password.placeholder = c?.hasPassword ? t("keepPassword") : "";
  $("clear-password").hidden = !c?.hasPassword;
  $("target-note").hidden = !c;
  $("advanced").open = Boolean(c?.drive || c?.readOnly || c?.keyFile || c?.protocol === "sftp");
  $("editor-feedback").hidden = true;
  updateEditor();
  $("editor").showModal();
  editor.name.focus();
}

function editorPayload() {
  return {
    id: editing?.id || "", password: editor.password.value, clearPassword: editor.clearPassword.checked,
    profile: {name: editor.name.value, protocol: editor.protocol.value, address: editor.address.value,
              port: Number(editor.port.value) || 0, folder: editor.folder.value, user: editor.user.value,
              keyFile: editor.keyFile.value, drive: editor.drive.value, readOnly: editor.readOnly.checked}
  };
}

function editorFeedback(label, error = false) {
  $("editor-feedback").hidden = false;
  $("editor-feedback").textContent = t(label);
  $("editor-feedback").classList.toggle("error", error);
}

function confirm(title, body, actionName, {titleArgs = [], bodyArgs = []} = {}) {
  const modal = $("confirm");
  $("confirm-title").textContent = t(title, ...titleArgs);
  $("confirm-body").textContent = t(body, ...bodyArgs);
  $("confirm-action").textContent = t(actionName);
  $("confirm-action").classList.toggle("danger", title === "removeTitle" || title === "replaceTitle");
  modal.returnValue = "cancel";
  modal.showModal();
  return new Promise(resolve => modal.addEventListener("close", () => resolve(modal.returnValue === "accept"), {once: true}));
}

function openPin(action, id) {
  if (busy) return;
  pinAction = action;
  $("pin-form").dataset.connection = id;
  const label = action === "pin" ? "download" : "unpin";
  $("pin-title").textContent = $("pin-submit").textContent = t(label);
  $("pin-description").textContent = t(action === "pin" ? "pinDescription" : "unpinDescription");
  $("pin-path").value = "";
  $("pin-dialog").showModal();
  $("pin-path").focus();
}

function openMerge(c, op) {
  run("review", {id: c.id, operationID: op.id}, result => {
    mergeReview = {id: c.id, operationID: op.id, serverSHA256: result.server.hash, localSHA256: result.local.hash,
                   ai: selectedAI(), task: null};
    $("text-model").textContent = mergeReview.ai.label;
    $("text-proposal").hidden = true;
    $("text-ask").disabled = $("text-draft").disabled = false;
    $("merge-file").textContent = op.path;
    textPanes["server-text"].load(result.server.text);
    textPanes["local-text"].load(result.local.text);
    textPanes["merge-text"].load(result.server.text);
    $("merge-dialog").showModal();
  });
}

async function requestTextAI(draft) {
  const session = mergeReview;
  if (!session || session.task || !await confirm("textConsent", "textConsentBody", "sendTexts", {titleArgs: [session.ai.label]})) return;
  if (mergeReview !== session) return;
  session.task = new AbortController();
  $("text-ask").disabled = $("text-draft").disabled = true;
  const output = $("text-advice");
  output.textContent = t("askingImageAI");
  try {
    const {id, operationID, serverSHA256, localSHA256, ai} = session;
    const reply = await api(draft ? "textDraft" : "textAdvice", {
      id, operationID, serverSHA256, localSHA256, provider: ai.provider, model: ai.model, language
    }, session.task.signal);
    if (mergeReview !== session) return;
    if (draft) {
      textPanes["ai-text-draft"].load(reply.merged);
      $("text-proposal").hidden = false;
      output.replaceChildren(element("strong", "", t("proposedDraft")));
    } else {
      const label = {keepRemote: "useRemote", keepLocal: "useLocal"}[reply.recommendation];
      output.replaceChildren(element("strong", "", label ? t("imageRecommendation", t(label)) : t("imageUndecided")));
    }
    const reasons = element("ul");
    for (const reason of reply.reasons || []) reasons.append(element("li", "", reason));
    output.append(element("p", "", reply.summary), reasons);
  } catch (error) {
    if (mergeReview === session) output.textContent = t(error.message);
  } finally {
    if (mergeReview === session) {
      session.task = null;
      $("text-ask").disabled = $("text-draft").disabled = false;
    }
  }
}

$("dismiss-message").append(icon("close"));
for (const node of document.querySelectorAll("[data-icon]")) node.append(icon(node.dataset.icon));
for (const node of document.querySelectorAll("[data-close]")) node.addEventListener("click", () => $(node.dataset.close).close());
$("new-connection").addEventListener("click", () => openEditor(null));
$("dismiss-message").addEventListener("click", () => announce(""));
const settingsFields = $("settings-form").elements;
const currentModelInput = () => settingsFields[settingsFields.aiProvider.value + "Model"];
let modelList = [], modelRequest;

function showModelChoices() {
  const value = currentModelInput().value.trim();
  const choices = $("model-options");
  const defaultName = t(settingsFields.aiProvider.value === "claude" ? "claudeDefault" : "cliDefault");
  choices.replaceChildren(new Option(defaultName, "default"));
  for (const [index, model] of modelList.entries()) {
    const label = model.name && model.name !== model.id ? model.name + " · " + model.id : model.id;
    choices.add(new Option(label + (model.isDefault ? " · " + t("cliDefault") : ""), String(index)));
  }
  choices.add(new Option(t("customModel"), "custom"));
  const index = modelList.findIndex(model => model.id === value);
  choices.value = index >= 0 ? String(index) : value ? "custom" : "default";
}

async function loadModelChoices() {
  modelRequest?.abort();
  const {signal} = modelRequest = new AbortController();
  const provider = settingsFields.aiProvider.value;
  for (const input of document.querySelectorAll("[data-model-input]")) input.closest("label").hidden = input !== currentModelInput();
  modelList = [];
  showModelChoices();
  $("model-tool-path").hidden = true;
  $("models-status").textContent = t("catalogLoading");
  $("refresh-models").disabled = true;
  try {
    const result = await api("modelCatalog", {provider}, signal);
    if (signal.aborted) return;
    $("model-tool-path").querySelector("code").textContent = result.path || "";
    $("model-tool-path").hidden = !result.path;
    if (result.error || result.catalog?.source !== "cli") throw new Error("catalog_unavailable");
    modelList = result.catalog.models || [];
    showModelChoices();
    $("models-status").textContent = modelList.length ? t("catalogCount", modelList.length) : t("catalogEmpty");
  } catch (error) {
    if (!signal.aborted) $("models-status").textContent = t(error.message === "catalog_cli_missing" ? error.message : "catalog_unavailable");
  } finally {
    if (!signal.aborted) $("refresh-models").disabled = false;
  }
}

$("refresh-models").addEventListener("click", loadModelChoices);
settingsFields.aiProvider.addEventListener("change", loadModelChoices);
$("settings-dialog").addEventListener("close", () => modelRequest?.abort());
$("model-options").addEventListener("change", event => {
  const input = currentModelInput(), choice = event.target.value;
  if (choice === "custom") {
    input.focus();
    input.select();
  } else {
    input.value = choice === "default" ? "" : modelList[Number(choice)].id;
  }
});
for (const input of document.querySelectorAll("[data-model-input]")) input.addEventListener("input", showModelChoices);

$("settings").addEventListener("click", () => {
  if (busy) return;
  $("app-version").textContent = state.version ? `Harborleaf ${state.version} · Windows x64` : "Harborleaf · Windows x64";
  $("settings-form").elements.language.value = state.language;
  const fields = $("settings-form").elements;
  fields.aiProvider.value = selectedAI().provider;
  fields.claudeModel.value = state.ai?.claudeModel || "";
  fields.codexModel.value = state.ai?.codexModel || "";
  $("settings-feedback").textContent = "";
  $("settings-dialog").showModal();
  loadModelChoices();
});
$("editor").addEventListener("close", () => { editor.password.value = ""; });
$("protocol-field").addEventListener("change", () => {
  if (editor.protocol.value === "sftp") $("advanced").open = true;
  updateEditor();
});
editor.keyFile.addEventListener("input", updateEditor);
$("test-connection").addEventListener("click", async () => {
  if (busy || !$("editor-form").reportValidity()) return;
  const data = editorPayload();
  $("test-connection").disabled = true;
  $("test-connection").textContent = t("testing");
  await run("test", data, () => editorFeedback("testPassed"), error => editorFeedback(error.message, true), false);
  $("test-connection").disabled = false;
  $("test-connection").textContent = t("testConnection");
});
$("editor-form").addEventListener("submit", event => {
  event.preventDefault();
  run("save", editorPayload(), result => {
    selected = result.id;
    selectedView = "overview";
    $("editor").close();
    announce("");
  }, error => editorFeedback(error.message, true));
});
$("pin-form").addEventListener("submit", event => {
  event.preventDefault();
  const id = $("pin-form").dataset.connection, path = $("pin-path").value;
  $("pin-dialog").close();
  act(pinAction, id, {path});
});
$("settings-form").addEventListener("submit", event => {
  event.preventDefault();
  const fields = $("settings-form").elements;
  const ai = {provider: fields.aiProvider.value, claudeModel: fields.claudeModel.value.trim(), codexModel: fields.codexModel.value.trim()};
  run("settings", {language: fields.language.value, ai}, () => $("settings-dialog").close(),
      error => { $("settings-feedback").textContent = t(error.message); });
});
$("text-ask").addEventListener("click", () => requestTextAI(false));
$("text-draft").addEventListener("click", () => requestTextAI(true));
$("use-text-draft").addEventListener("click", () => {
  if (!mergeReview || $("text-proposal").hidden) return;
  textPanes["merge-text"].load(textPanes["ai-text-draft"].contents());
  $("merge-text").focus();
});
$("merge-form").addEventListener("submit", async event => {
  event.preventDefault();
  if (!mergeReview || busy || !await confirm("replaceTitle", "replaceBody", "saveMerge")) return;
  const {id, operationID, serverSHA256, localSHA256} = mergeReview;
  const text = textPanes["merge-text"].contents();
  run("merge", {id, operationID, merge: {serverSHA256, localSHA256, text}}, () => $("merge-dialog").close(),
      error => { $("text-advice").textContent = t(error.message); });
});
$("merge-dialog").addEventListener("close", () => {
  mergeReview?.task?.abort();
  mergeReview = null;
  $("text-advice").replaceChildren();
  for (const pane of Object.values(textPanes)) pane.load("");
});
translate();
poll();

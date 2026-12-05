const $ = (id) => document.getElementById(id);
const clamp = (value) => Math.min(1, Math.max(0, value));
const ease = (value) => {
  const x = clamp(value);
  return x * x * (3 - 2 * x);
};
const fade = (time, start, end) => ease((time - start) / (end - start));
const lerp = (start, end, fraction) => start + (end - start) * fraction;

function place(id, x, y, scale = 1, opacity = 1, z) {
  const item = $(id);
  item.style.transform = `translate(${x}px, ${y}px) scale(${scale})`;
  item.style.opacity = opacity;
  item.style.visibility = opacity <= .001 ? "hidden" : "visible";
  if (z !== undefined) item.style.zIndex = z;
}

const rootItems = [
  ["data", "folder"], ["drafts", "folder"], ["figures", "folder"], ["notes", "folder"],
  ["previews", "folder"], ["Fig3.pdf", "pdf"], ["README.md", "md"], ["summary.csv", "csv"]
];
const previewItems = [["methods.md", "md"], ["Fig4.pdf", "pdf"]];
const folderName = "previews";
const fileName = previewItems[0][0];
const badges = ["ready", "online", "pending", "downloading", "conflict"];

for (const [name, icon] of [...rootItems, ...previewItems]) {
  const cell = document.createElement("div");
  cell.className = "item";
  cell.id = `item-${name}`;
  cell.innerHTML = `<div class="ico"><img src="assets/icon-${icon}.png"><div class="badge">` +
    badges.map((badge) => `<img data-b="${badge}" src="assets/badge-${badge}.png">`).join("") +
    `</div></div><span>${name}</span>`;
  $("grid").appendChild(cell);
}

function showFolder(inPreviews) {
  for (const [name] of rootItems) $(`item-${name}`).hidden = inPreviews;
  for (const [name] of previewItems) $(`item-${name}`).hidden = !inPreviews;
  $("finder-title").textContent = inPreviews ? folderName : "实验室文件";
  $("finder-status").textContent = inPreviews ? `实验室文件  ›  ${folderName} · 2 项` : "8 项，可用 412.6 GB";
}

function setBadge(name, state) {
  const cell = $(`item-${name}`);
  cell.dataset.badge = state;
  for (const image of cell.querySelectorAll(".badge img")) {
    image.style.opacity = image.dataset.b === state ? 1 : 0;
  }
}

for (const name of ["data", "drafts", "figures", "summary.csv"]) setBadge(name, "online");
for (const name of ["notes", "Fig3.pdf", "README.md", "Fig4.pdf"]) setBadge(name, "ready");

const textBase = "# 方法\n\n## 数据采集\n被试在隔音室内聆听 153 段自然声音，每段 2 秒。\n";
const textChange = "采样率 2000 Hz，在线参考电极为右侧乳突。";
$("tebase").textContent = textBase;
$("server-line").textContent = textChange;
$("compress").textContent = `压缩“${folderName}”`;


const finder = { x: 116, y: 222, scale: 1.09 };
const sshEditor = { x: 116, y: 216, scale: .94 };
const mergePanel = { x: 116, y: 224, scale: 1.2 };
const confirmation = { x: 920, y: 541, scale: 1 };
const click = {
  saveConnection: 6.15, select: 9.15, context: 9.7, pin: 12.35, folder: 14.4, file: 15.35, save: 17.5,
  request: 25.8, useMerge: 35.15, replace: 37.75,
};
const phase = {
  finder: 7.6, pin: 8.85, downloaded: 13.35, offline: 13.95, saved: 17.75,
  reconnect: 19.15, synced: 20.35, conflict: 21.5, draft: 27.1, end: 39.45,
};

function center(rect) {
  return { x: rect.left + rect.width / 2, y: rect.top + rect.height / 2 };
}

// Native renders use fixed-size windows. Give a control's position in that window.
function windowPoint(window, x, y) {
  return { x: window.x + x * window.scale, y: window.y + y * window.scale };
}

// Measure the Finder icon and menu after placement so they share viewport coordinates.
function measure() {
  place("finder", finder.x, finder.y, finder.scale);
  showFolder(false);
  const icon = $(`item-${folderName}`).querySelector(".ico").getBoundingClientRect();
  const folderPoint = center(icon);
  const menu = { x: icon.right + 8, y: folderPoint.y + 5 };
  place("ctx", menu.x, menu.y);
  const pinPoint = center($("m-pin").getBoundingClientRect());
  showFolder(true);
  const filePoint = center($(`item-${fileName}`).querySelector(".ico").getBoundingClientRect());

  place("merge-confirm", confirmation.x, confirmation.y, confirmation.scale);
  const replacePoint = center($("replace").getBoundingClientRect());
  return {
    menu,
    sshCursor: [
      { t: 1.45, x: 720, y: 580 },
      { t: 2.15, ...windowPoint(sshEditor, 568, 255) },
      { t: 5.4, ...windowPoint(sshEditor, 568, 255) },
      { t: click.saveConnection, ...windowPoint(sshEditor, 586, 730), action: "click" },
    ],
    finderCursor: [
      { t: phase.pin, x: 920, y: 540 },
      { t: click.select, ...folderPoint, action: "click" },
      { t: click.context, ...folderPoint, action: "context" },
      { t: 10.45, ...folderPoint },
      { t: 10.95, x: menu.x + 32, y: menu.y + 22 },
      { t: 11.75, ...pinPoint },
      { t: click.pin, ...pinPoint, action: "click" },
      { t: 12.7, ...pinPoint },
      { t: 13.3, ...folderPoint },
      { t: click.folder, ...folderPoint, action: "double" },
      { t: 14.68, ...folderPoint },
      { t: click.file, ...filePoint, action: "double" },
      { t: 15.68, ...filePoint },
    ],
    mergeCursor: [
      { t: 24.3, x: 507, y: 829 },
      { t: 25.25, ...windowPoint(mergePanel, 135, 466) },
      { t: click.request, ...windowPoint(mergePanel, 135, 466), action: "click" },
      { t: click.request + .15, ...windowPoint(mergePanel, 135, 466) },
      { t: phase.draft, x: 815, y: 821 },
      { t: 34.05, x: 815, y: 821 },
      { t: 34.65, ...windowPoint(mergePanel, 638, 565) },
      { t: click.useMerge, ...windowPoint(mergePanel, 638, 565), action: "click" },
      { t: click.useMerge + .3, ...windowPoint(mergePanel, 638, 565) },
      { t: 37.15, ...replacePoint },
      { t: click.replace, ...replacePoint, action: "click" },
    ],
  };
}

function drawCursor(time, keys, opacity) {
  let point = keys[0];
  for (const next of keys.slice(1)) {
    if (time < next.t) {
      const progress = fade(time, point.t, next.t);
      point = { x: lerp(point.x, next.x, progress), y: lerp(point.y, next.y, progress) };
      break;
    }
    point = next;
  }
  place("cursor", point.x - 3, point.y - 2, 1, opacity);
  const action = keys.findLast((event) => event.action && event.t <= time);
  let elapsed = action ? time - action.t : 1;
  if (action?.action === "double" && elapsed >= .14 && elapsed < .36) elapsed -= .14;
  const progress = clamp(elapsed / .32);
  $("ripple").style.borderColor = action?.action === "context" ? "#cc730f" : "#2a71e8";
  place("ripple", action?.x ?? 0, action?.y ?? 0, .4 + progress * .8, (1 - progress) * .85 * opacity);
}

const chapters = [
  [0, "SFTP 直接用本机的 SSH 配置", "终端里用 ssh lab-server，Harborleaf 里也填同一个别名。", "Use the same SFTP host alias you already use in Terminal."],
  [phase.finder, "连接后，服务器文件就在 Finder 里", "安装好扩展后，可以在 Finder 里直接管理下载和同步。", "Connect to SFTP and open the remote folder in Finder."],
  [phase.pin, "右键下载 previews，断网也能用", "等绿色勾出现，再断网打开里面的文件。", "Right-click previews and keep it on this Mac for offline use."],
  [phase.offline, "断网照常编辑，联网自动上传", "打开刚下载的 methods.md，保存后等 Harborleaf 同步。", "Edit offline. Harborleaf automatically uploads your changes when you reconnect."],
  [phase.conflict, "两边都改了，让 AI 起草合并", "服务器版和本机版都保留。这里用 Claude 合并 notes/methods.md。", "Harborleaf keeps both versions. Ask Claude for a draft merge."],
  [phase.draft, "预览合并稿，核对两边的修改", "这次合并保留了服务器版的统计方法，也保留了本机版的采样率。", "Review the draft and check that both edits made it into the merge."],
  [click.useMerge, "你确认后，Harborleaf 才保存", "合并结果替换服务器版，本机版本继续保留为副本。", "Approve the draft before it replaces the server version. Your Mac copy is kept."],
];

function drawChapter(time) {
  const [, headline, description, subtitle] = chapters.findLast(([start]) => time >= start) ?? chapters[0];
  $("headline").textContent = headline;
  $("description").textContent = description;
  $("subtitle").textContent = subtitle;
}

function drawFinder(time) {
  const { x, y, scale } = finder;
  const visible = fade(time, phase.finder, phase.finder + .28) *
    (1 - fade(time, phase.conflict - .15, phase.conflict + .15));
  place("finder", x, y, scale, visible, 10);
  showFolder(time >= click.folder + .24);
  $(`item-${folderName}`).classList.toggle("sel", time >= click.select);
  $(`item-${fileName}`).classList.toggle("sel", time >= click.file - .2);
  const folderBadge = time < click.pin ? "online" : time < phase.downloaded ? "downloading" : "ready";
  setBadge(folderName, folderBadge);
  setBadge(fileName, time >= phase.saved && time < phase.synced ? "pending" : "ready");

  const { menu } = geometry;
  const menuOpacity = fade(time, click.context, click.context + .13) * (1 - fade(time, click.pin, click.pin + .16));
  place("ctx", menu.x, menu.y, 1, menuOpacity);
  $("m-pin").classList.toggle("hot", time >= 11.7 && time <= click.pin + .16);

  const downloaded = time >= phase.downloaded;
  $("download-badge").src = `assets/badge-${downloaded ? "ready" : "downloading"}.png`;
  $("download-state").textContent = downloaded ? "已下载，断网也能用" : "正在下载";
  const downloadOpacity = fade(time, click.pin + .18, click.pin + .42) *
    (1 - fade(time, phase.offline - .05, phase.offline + .15));
  place("download", 1284, 318, 1, downloadOpacity);
}

function drawEdit(time) {
  const offline = time >= phase.offline && time < phase.reconnect;
  const editorIn = fade(time, click.file + .12, click.file + .38);
  const editorOut = fade(time, phase.conflict - .18, phase.conflict + .12);
  $("wifi-on").style.display = offline ? "none" : "block";
  $("wifi-off").style.display = offline ? "block" : "none";
  $("appname").textContent = time < phase.finder || time >= phase.conflict ? "Harborleaf" :
    time >= click.file ? "文本编辑" : "Finder";

  place("textedit", 516, 405 + (1 - editorIn) * 12, 1.10, editorIn * (1 - editorOut), 13);
  const editing = time >= 16.1 && time < phase.saved;
  const typed = Math.round(textChange.length * clamp((time - 16.1) / 1.15));
  $("tetitle").textContent = editing ? `${fileName} — 已编辑` : fileName;
  $("techange").textContent = textChange.slice(0, typed);
  $("caret").style.visibility = editing ? "visible" : "hidden";
  $("save-key").style.visibility = time >= click.save && time < phase.saved + .6 ? "visible" : "hidden";

  $("native-offline").hidden = !offline;
  $("native-online").hidden = offline;
  const statusOpacity = offline ? fade(time, phase.offline, phase.offline + .24) :
    fade(time, phase.synced, phase.synced + .24) * (1 - editorOut);
  place("native-status", 1284, 278, .67, statusOpacity);

  const synced = time >= phase.synced;
  const reconnecting = time >= phase.reconnect;
  $("sync-state").textContent = synced ? "服务器副本 · 已更新" : reconnecting ? "正在自动上传" : "已在本机保存";
  $("server-state").textContent = synced ? "服务器副本收到了这行修改。" :
    reconnecting ? "正在把修改同步到服务器。" : "等待联网后上传。";
  $("server-line").hidden = !synced;
  const opacity = fade(time, phase.saved, phase.saved + .22) * (1 - editorOut);
  const statusGap = reconnecting ? fade(time, phase.synced, phase.synced + .24) : 1;
  place("server", 1284, 278 + statusGap * 87, 1, opacity);
}

function drawSSH(time) {
  const opacity = 1 - fade(time, phase.finder - .25, phase.finder + .15);
  place("ssh-editor", sshEditor.x, sshEditor.y, sshEditor.scale, opacity);
  place("ssh-config", 835, 241, 1, opacity);
  $("ssh-focus").style.opacity = fade(time, .9, 1.2);
}

function drawMerge(time) {
  const { x, y, scale } = mergePanel;
  const shown = fade(time, phase.conflict, phase.conflict + .28);
  const loading = fade(time, click.request, click.request + .2);
  const draft = fade(time, phase.draft, phase.draft + .22);
  const confirmed = fade(time, click.replace, click.replace + .22);
  place("recovery", x, y, scale, shown * (1 - loading), 15);
  place("merge-loading", x, y, scale, loading * (1 - draft), 16);
  place("merge", x, y, scale, draft * (1 - confirmed), 16);
  $("request-focus").style.opacity = fade(time, 24.5, 24.75);
  $("apply-focus").style.opacity = fade(time, 33.7, 33.95);

  $("merge-note-title").textContent = time >= click.replace ? "已采用合并结果" :
    time >= phase.draft ? "合并稿保留了两份修改" : "两个版本各有要保留的内容";
  $("merge-note-footer").textContent = time >= click.replace ? "本机版本仍保留为冲突副本。" :
    time >= phase.draft ? "合并稿里缺少原有的行时，Harborleaf 会提示你核对。" :
    time >= click.request ? "正在起草。演示缩短了等待时间。" : "在设置中开启「AI 冲突建议」后可用，默认关闭。";
  place("merge-notes", lerp(1060, 615, confirmed), lerp(271, 350, confirmed), 1, shown);
  const dialog = fade(time, click.useMerge, click.useMerge + .18) * (1 - confirmed);
  place("merge-confirm", confirmation.x, confirmation.y, confirmation.scale, dialog);
}

function render(time) {
  drawChapter(time);
  drawSSH(time);
  drawFinder(time);
  drawEdit(time);
  drawMerge(time);

  if (time < phase.finder) {
    drawCursor(time, geometry.sshCursor, fade(time, 1.45, 1.75) * (1 - fade(time, 6.4, 6.8)));
  } else if (time < phase.conflict) {
    drawCursor(time, geometry.finderCursor, fade(time, phase.pin, phase.pin + .22) * (1 - fade(time, 15.68, 15.95)));
  } else {
    const request = fade(time, 24.3, 24.58) * (1 - fade(time, 25.96, 26.15));
    const review = fade(time, 34.05, 34.3) * (1 - fade(time, 37.97, 38.22));
    drawCursor(time, geometry.mergeCursor, Math.max(request, review));
  }

  place("endcard", 0, 0, 1, fade(time, phase.end, phase.end + .33));
  for (const id of ["appwin", "menupanel", "legend"]) place(id, 0, 0, 1, 0);
}

function prepareStill(time) {
  render(time);
  for (const id of ["section", "subtitle", "cursor", "ripple"]) $(id).style.visibility = "hidden";
}

const stills = {
  finder() {
    prepareStill(12.05);
    place("legend", 1520, 250);
  },
  offline() {
    prepareStill(18.6);
  },
  conflict() {
    prepareStill(30);
    place("merge-notes", 0, 0, 1, 0);
    place("recovery", 80, 120, 1.2, 1, 21);
    place("merge", 1010, 300, 1.15, 1, 22);
    $("request-focus").style.opacity = 0;
  },
  hero() {
    prepareStill(phase.finder + .4);
    $("hero").style.display = "block";
    $("appname").textContent = "Finder";
    place("appwin", 820, 420, 1, 1, 12);
    place("finder", 90, 470, .95, 1, 11);
    setBadge("notes", "pending");
    setBadge("figures", "ready");
    const menuBarIcon = center($("hlglyph").getBoundingClientRect());
    place("menupanel", menuBarIcon.x - 410, 42, 1.25, 1, 45);
    $("hlglyph").classList.add("open");
  },
};

const params = new URLSearchParams(location.search);
let geometry;
window.ready = false;
Promise.all([...document.images].filter((image) => image.hasAttribute("src")).map(async (image) => {
  try {
    await image.decode();
  } catch {
    throw new Error(`missing ${image.src}`);
  }
})).then(async () => {
  await document.fonts.ready;
  geometry = measure();
  const still = params.get("still");
  if (still) stills[still]();
  else render(Number(params.get("t") || 0));
  window.ready = true;
}).catch((error) => { window.failed = String(error); });
window.render = render;
window.DURATION = 42;
window.GIF_RANGES = [[0, 7], [22.3, 39.3]];

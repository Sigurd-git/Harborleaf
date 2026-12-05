// All camera positions use points in the original macOS window, before scaling.
const byId = (id) => document.getElementById(id);
const clamp = (t, lo = 0, hi = 1) => Math.min(hi, Math.max(lo, t));
const ease = (t) => { const n = clamp(t); return n * n * (3 - 2 * n); };
const lerp = (a, b, t) => a + (b - a) * t;
const WINDOW_SIZE = {
  'editor-filled-sftp': [640, 760], 'main-several': [1040, 720],
  'main-offline': [1040, 720], 'main-uploading': [1040, 720], 'finder-selected': [916, 630], 'finder-context': [916, 630], 'finder-pin': [916, 630],
  'recovery-merge-offered': [720, 600], 'merge-ready': [720, 600], 'confirm-system-0': [260, 276],
};
const chapters = [
  {start: 0, page: 'cover', name: '产品演示', english: 'Your remote folders, right in Finder.'},
  {start: 3.2, name: '连接', category: 'SFTP 连接', title: '同一个<br><em class="latin">SSH</em> 别名。',
   body: '在「SSH 别名或主机」填入<br>终端里已经能用的别名。', detail: 'ssh lab-server',
   source: 'Harborleaf · 新建连接', english: 'Use the same SSH alias that already works in Terminal.'},
  {start: 11.5, name: '下载', category: 'Finder', title: '在 <em class="latin">Finder</em><br>留一份。',
   body: '右键点 previews 文件夹。<br>选「下载到这台 Mac，<br>断网也能用」。',
   source: 'macOS · Finder 右键菜单', english: 'Right-click previews and download the folder for offline use.'},
  {start: 17, name: '同步', theme: 'mint', category: '离线编辑', title: '离线保存，<br><em>联网上传。</em>',
   body: '完整下载的文件可以离线编辑。<br>联网后，修改自动上传。',
   source: 'Harborleaf · 连接详情', english: 'Save offline. Changes upload automatically when you reconnect.'},
  {start: 22, name: '冲突', theme: 'dark', category: '文本冲突', title: '一份文件，<br><em>两处修改。</em>',
   body: '两份原稿都保留。开启<br>「AI 冲突建议」，让 Claude<br>起草合并。',
   source: 'Harborleaf · 冲突处理', english: 'Both versions are kept. Ask Claude to draft a merge.'},
  {start: 28.4, name: '核对', theme: 'dark', category: 'AI 合并预览', title: '两边的改动，<br><em>逐行核对。</em>',
   body: '核对本机版改动的采样率，<br>以及服务器版新增的统计方法。',
   source: 'Harborleaf · 合并预览', english: 'Check that both the sampling rate and the statistics section made it in.'},
  {start: 34.9, name: '保存', theme: 'mint', category: '确认保存', title: '最后一步，<br><em>由你确认。</em>',
   body: '确认后，合并稿会上传。<br>原来的本机版保留为副本。',
   source: 'Harborleaf · 合并预览', english: 'Approve the replacement. Your original Mac copy is kept.'},
  {start: 39.4, page: 'outro', theme: 'dark', name: '项目主页', english: 'Harborleaf for macOS and Linux'},
];
window.DURATION = 42;
window.GIF_RANGES = [[4.1, 9.8], [23, 27.7], [29.5, 33.75], [35.9, 38.85]];
const stills = {hero: 2.1, finder: 15.4, offline: 19.4, conflict: 33.4};
const stillCaptions = {hero: 'OpenSSH   /   Finder   /   AI-assisted merge', finder: 'Finder   /   Offline availability',
  offline: 'Harborleaf   /   Offline status', conflict: 'Harborleaf   /   Merge preview'};

const plate = byId('plate'), camera = byId('camera'), image = byId('native-shot');
const progress = byId('progress');
for (const [i, chapter] of chapters.entries()) {
  const segment = document.createElement('i');
  segment.style.flex = (chapters[i + 1]?.start ?? window.DURATION) - chapter.start;
  progress.appendChild(segment);
}

// A key is [time, centerX, centerY, visibleWidth]. "Full" leaves a little mat around the window.
function keyFull(time, name) {
  const [w, h] = WINDOW_SIZE[name];
  const scale = Math.min((plate.clientWidth - 36) / w, (plate.clientHeight - 22) / h);
  return [time, w / 2, h / 2, plate.clientWidth / scale];
}
function shot(name, t, keys) {
  const [w, h] = WINDOW_SIZE[name], W = plate.clientWidth, H = plate.clientHeight;
  const path = 'native/' + name + '.png';
  if (image.getAttribute('src') !== path) image.src = path;
  plate.dataset.shot = name;
  let current = keys[0].slice(1);
  for (let i = 1; i < keys.length; i++) {
    const previous = keys[i - 1], next = keys[i];
    const p = ease((t - previous[0]) / (next[0] - previous[0]));
    current = previous.slice(1).map((v, j) => lerp(v, next[j + 1], p));
    if (t < next[0]) break;
  }
  const [cx, cy, viewW] = current, scale = W / viewW;
  const width = w * scale, height = h * scale;
  const x = width <= W ? (W - width) / 2 : clamp(W / 2 - cx * scale, W - width, 0);
  const y = height <= H ? (H - height) / 2 : clamp(H / 2 - cy * scale, H - height, 0);
  camera.style.width = width.toFixed(2) + 'px';
  camera.style.transform = 'translate(' + x.toFixed(2) + 'px,' + y.toFixed(2) + 'px)';
  return {x, y, scale};
}

// The outlined rectangle is an editorial focus guide in the camera layer.
function focus(view, bounds, strength) {
  const indicator = byId('focus');
  indicator.style.display = 'block';
  indicator.style.left = (view.x + bounds[0] * view.scale).toFixed(2) + 'px';
  indicator.style.top = (view.y + bounds[1] * view.scale).toFixed(2) + 'px';
  indicator.style.width = (bounds[2] * view.scale).toFixed(2) + 'px';
  indicator.style.height = (bounds[3] * view.scale).toFixed(2) + 'px';
  indicator.style.opacity = strength.toFixed(2);
}
function filmCamera(index, t) {
  byId('focus').style.display = 'none';
  if (index === 1) {
    const name = 'editor-filled-sftp';
    const view = shot(name, t, [keyFull(0, name), keyFull(.8, name), [2.0, 459, 235, 361],
      [5.7, 459, 235, 361], keyFull(6.9, name), keyFull(8.3, name)]);
    if (t >= 3.6) byId('description').innerHTML = '账号、密钥和跳板机，<br>都沿用这台 Mac 的 SSH 配置。';
    if (t >= 2 && t < 5.7) focus(view, [538, 242, 81, 27], ease((t - 2) / .28));
    if (t >= 7) focus(view, [551, 713, 69, 32], ease((t - 7) / .25));
    return;
  }
  if (index === 2) {
    const name = t < 1.6 ? 'finder-selected' : t < 3.1 ? 'finder-context' : 'finder-pin';
    return shot(name, t, [keyFull(0, name), [.75, 548, 122, 520], [1.7, 548, 126, 520],
      [3.35, 676, 449, 412], [5.5, 676, 449, 412]]);
  }
  if (index === 3) {
    const online = t >= 3.3, name = online ? 'main-uploading' : 'main-offline';
    return online ? shot(name, t, [[3.3, 490, 146, 426], [3.9, 490, 146, 426]])
      : shot(name, t, [keyFull(0, name), [.9, 496, 146, 443]]);
  }
  if (index === 4) {
    const name = 'recovery-merge-offered';
    const view = shot(name, t, [keyFull(0, name), keyFull(.5, name), [1.5, 351, 198, 690],
      [3.4, 351, 198, 690], [4.6, 170, 411, 325]]);
    if (t >= 4.8) focus(view, [36, 451, 202, 28], ease((t - 4.8) / .28));
    return;
  }
  if (index === 5) {
    const name = 'merge-ready';
    const view = shot(name, t, [keyFull(0, name), keyFull(.65, name), [1.9, 220, 290, 425],
      [3.7, 220, 290, 425], [4.4, 222, 328, 430]]);
    if (t >= 2 && t < 3.6) focus(view, [32, 282, 258, 20], ease((t - 2) / .24));
    if (t >= 4.5) focus(view, [32, 312, 112, 20], ease((t - 4.5) / .25));
    return;
  }
  if (index === 6) {
    if (t < 1.5) {
      const view = shot('merge-ready', t, [[0, 545, 493, 405], [.6, 548, 525, 356]]);
      if (t >= .55) focus(view, [572, 549, 128, 35], ease((t - .55) / .22));
    } else {
      const name = 'confirm-system-0';
      const view = shot(name, t, [keyFull(1.5, name), keyFull(1.85, name), [2.6, 130, 171, 430]]);
      if (t >= 3.15) focus(view, [132, 231, 113, 32], ease((t - 3.15) / .28));
      byId('source-label').textContent = 'macOS · 原生替换确认框';
    }
  }
}

function render(time, still = '') {
  const index = Math.max(0, chapters.findLastIndex((scene) => time >= scene.start));
  const scene = chapters[index], local = time - scene.start;
  const page = scene.page || 'feature';
  for (const name of ['cover','feature','outro']) byId(name).classList.toggle('active', name === page);
  byId('stage').className = scene.theme || '';
  byId('chapter').innerHTML = still ? 'macOS 文件工作流' : '<b>' + String(index + 1).padStart(2, '0') + ' / 08</b>' + scene.name;
  byId('subtitle').textContent = still ? stillCaptions[still] : scene.english;
  byId('runtime').textContent = still ? '' : '0:' + String(Math.floor(time)).padStart(2,'0') + ' / 0:42';
  progress.style.display = still ? 'none' : 'flex';
  [...progress.children].forEach((s, i) => s.classList.toggle('played', i <= index));
  const enter = still ? 1 : ease(local / .48);
  if (page === 'feature') {
    byId('category').textContent = scene.category;
    byId('selection-crop').style.display = still === 'finder' ? 'block' : 'none';
    byId('title').innerHTML = scene.title;
    byId('description').innerHTML = scene.body;
    byId('detail').textContent = scene.detail || '';
    byId('detail').className = index === 1 ? 'command' : '';
    byId('source-label').textContent = scene.source;
    byId('copy').style.translate = '0 ' + ((1 - enter) * 12).toFixed(1) + 'px';
    filmCamera(index, local);
  } else {
    const item = document.querySelector(page === 'cover' ? '.cover-window' : '.end-art img');
    item.style.translate = '0 ' + ((1 - (still ? 1 : ease(local / 1.1))) * 19).toFixed(1) + 'px';
  }
}
window.render = render;
const params = new URLSearchParams(location.search);
async function loadStage() {
  // Decode the next window before the first timeline frame, even when a seek jumps directly to it.
  const assets = [...new Set([...Object.keys(WINDOW_SIZE).map(n => 'native/' + n + '.png'), 'native/app-icon.png', 'folder.webp'])];
  window.sourceImages = await Promise.all(assets.map(async (path) => {
    const asset = new Image();
    asset.src = path;
    try { await asset.decode(); } catch { throw Error('Missing or invalid asset: ' + path); }
    return asset;
  }));
  const still = params.get('still');
  render(still ? stills[still] : Number(params.get('t') || 0), still || '');
  await document.fonts.ready;
  window.ready = true;
}
loadStage().catch((error) => { window.failed = String(error); });

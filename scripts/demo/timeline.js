// The two editions share artwork, camera positions and timing. Each has its own UI captures and text.
const params = new URLSearchParams(location.search);
const language = params.get('lang') === 'en' ? 'en' : 'zh';
const $ = (id) => document.getElementById(id);
const text = (english, chinese) => language === 'en' ? english : chinese;
document.documentElement.lang = language === 'en' ? 'en' : 'zh-CN';
const cover = {
  heading: text('Remote folders,<br>at home in <em>Finder</em>', '让远端文件，<br>在 <em>Finder</em> 靠岸'),
  body: text('Keep the files you need on your computer. Edit offline and sync when you reconnect.',
             '把需要的文件留在本机。断网也能编辑，联网后自动上传。')
};
const outro = {
  heading: text('Start with<br>one <em>folder</em>', '从一个文件夹<br>开始'),
  body: text('Get Harborleaf and follow the guide for your computer.', '下载 Harborleaf，按系统指南连接你的文件夹。')
};
const scenes = [
  {start:0, page:'cover', chapter:text('Product film','产品演示'),
   caption:text('Bring WebDAV, FTP, FTPS and SFTP folders to your computer.','把 WebDAV、FTP、FTPS 和 SFTP 文件夹接入本机。')},
  {start:4, shot:'connection', chapter:'SFTP', theme:'paper',
   category:text('Connection settings','连接设置'), title:text('Use your<br><em>SSH alias</em>','沿用你的<br><em>SSH</em> 别名'),
   body:text('Enter the alias that works in Terminal. Harborleaf reuses your keys and jump hosts.',
             '填入终端里已经能连通的别名，沿用本机的密钥和跳板机。'), detail:'ssh lab-server',
   source:text('Linux desktop · Connection settings','Linux 桌面版 · 连接设置'),
   caption:text('Test the connection, save it, then open the server folder.','测试成功后保存连接，再打开服务器文件夹。'),
   focus:[.48,.28,.90]},
  {start:10.2, shot:'finder', chapter:'Finder', theme:'paper',
   category:text('Offline files','离线文件'),title:text('Take a folder<br><em>with you</em>','把文件夹<br>带在身边'),
   body:text('In Finder, open the folder’s context menu and download it for offline use.',
             '在 Finder 里右键点文件夹，选择下载到这台 Mac 供断网使用。'),
   source:text('macOS · Finder menu excerpt','macOS · Finder 菜单节选'),
   caption:text('Wait until every file you want to edit has finished downloading.','等需要编辑的文件全部下载完成，就可以离线使用。')},
  {start:16.6, shot:'offline', chapter:text('Offline editing','离线编辑'),theme:'dark',
   category:text('Local copy','本地副本'),title:text('Keep editing<br><em>offline</em>','断网以后，<br>照常保存'),
   body:text('Open a fully downloaded file and save your changes. They stay on this computer.',
             '打开已经完整下载的文件并保存修改。改动先留在这台电脑上。'),
   source:text('Linux desktop · Transfer queue','Linux 桌面版 · 传输队列'),
   caption:text('The change to methods.md is waiting to upload.','对 methods.md 的修改正在本机等待上传。'),focus:[.61,.255,.76]},
  {start:22.4, shot:'uploading', chapter:text('Reconnecting','恢复连接'),theme:'paper',
   category:text('Server copy','服务器副本'),title:text('Reconnect<br>to <em>sync</em>','重新联网，<br>自动上传'),
   body:text('When the server is reachable again, Harborleaf sends the changes from the queue.',
             '再次连上服务器时，Harborleaf 会自动上传队列里的修改。'),
   source:text('Linux desktop · Transfer queue','Linux 桌面版 · 传输队列'),
   caption:text('Watch the file move from pending to uploading.','文件从等待上传变为正在上传。'),focus:[.61,.255,.76]},
  {start:27.3, shot:'conflict', chapter:text('File conflicts','文件冲突'),theme:'dark',
   category:text('Two versions','两个版本'),title:text('Keep <em>both</em><br>versions','两边改过，<br>两份都留'),
   body:text('The server keeps the original path. Your local edits are saved as a separate copy.',
             '服务器版留在原路径，本机的修改另存为同目录下的副本。'),
   source:text('Linux desktop · File conflicts','Linux 桌面版 · 文件冲突'),
   caption:text('With AI suggestions enabled, you can ask Claude or ChatGPT to draft a text merge.','开启 AI 冲突建议后，可以请 Claude 或 ChatGPT 起草文本合并稿。'),focus:[.61,.45,.76]},
  {start:32.7, shot:'merge', chapter:text('Merge review','核对合并稿'),theme:'dark',
   category:text('Your approval','由你确认'),title:text('Review before<br>you <em>save</em>','核对合并稿，<br>再决定保存'),
   body:text('Check the recording rate from the local file and the statistics from the server before accepting the draft.',
             '核对本机版的采样率，以及服务器版新增的统计方法，确认后再保存。'),
   source:text('Linux desktop · Merge preview','Linux 桌面版 · 合并预览'),
   caption:text('The original local version remains available as a separate file.','保存合并结果后，原来的本机版仍会保留为副本。'),focus:[.40,.28,.84]},
  {start:38.9, page:'outro', chapter:text('Get Harborleaf','获取 Harborleaf'),
   caption:text('Downloads, guides and source code are available on GitHub.','在 GitHub 仓库中获取下载、使用指南和源码。')}
];
window.DURATION = 42;
window.GIF_RANGES = [[.7,2.1],[5.5,7.2],[10.8,13.5],[17.1,19.4],[23.1,24.6],[28.2,29.8],[33.5,36.0]];
window.SUBTITLES = scenes.map((s,i) => [s.start, scenes[i+1]?.start ?? window.DURATION, s.caption]);
const stills = {hero:1.8,connection:7.3,finder:14,offline:20.4,conflict:35.9};
const period = '<span class="period">' + text('.','。') + '</span>';
$('cover-title').innerHTML = cover.heading + period;
$('cover-body').textContent = cover.body;
$('outro-title').innerHTML = outro.heading + period;
$('outro-body').textContent = outro.body;
$('menu-title').textContent = text('Harborleaf · Finder actions','Harborleaf · Finder 操作');
$('keep').textContent = text('Download to This Mac for Offline Use','下载到这台 Mac，断网也能用');
$('release').textContent = text('Stop Keeping on This Mac','不再保留在这台 Mac');
$('sync').textContent = text('Sync Now','立即同步');
$('language-label').textContent = text('简体中文','English');
for (const [index, scene] of scenes.entries()) {
  const segment = document.createElement('i');
  segment.style.flexGrow = (scenes[index+1]?.start ?? window.DURATION) - scene.start;
  $('progress').append(segment);
}
const sources = new Map();
const clamp = (n,low,high) => Math.max(low,Math.min(n,high));
function ease(n) { const t=clamp(n,0,1); return t*t*(3-2*t); }

function positionCamera(scene, local, still) {
  const finder = scene.shot === 'finder';
  $('finder').hidden = !finder;
  $('camera').hidden = finder;
  if (finder) {
    document.querySelector('.menu-excerpt').classList.toggle('selected',still || local > 1.15);
    return;
  }
  const asset=sources.get(scene.shot);
  if ($('shot').getAttribute('src') !== asset.getAttribute('src')) $('shot').src=asset.getAttribute('src');
  const W=$('plate').clientWidth,H=$('plate').clientHeight,w=asset.naturalWidth,h=asset.naturalHeight;
  const fit=Math.min((W-46)/w,(H-38)/h);
  const [cx,cy,part]=scene.focus;
  const zoom=W/(part*w);
  const p=still ? 1 : ease((local-.45)/1.25);
  const scale=fit+(zoom-fit)*p;
  const x0=(W-w*fit)/2, y0=(H-h*fit)/2;
  const x1=clamp(W/2-cx*w*zoom,W-w*zoom,0), y1=clamp(H/2-cy*h*zoom,H-h*zoom,0);
  $('camera').style.width=(w*scale).toFixed(2)+'px';
  $('camera').style.height=(h*scale).toFixed(2)+'px';
  $('camera').style.transform='translate('+(x0+(x1-x0)*p).toFixed(2)+'px,'+(y0+(y1-y0)*p).toFixed(2)+'px)';
}

function render(time, still='') {
  const index=Math.max(0,scenes.findLastIndex(s=>s.start<=time));
  const scene=scenes[index], local=time-scene.start, page=scene.page||'feature';
  $('stage').className=scene.page ? 'coastal' : scene.theme;
  for (const name of ['cover','feature','outro']) $(name).classList.toggle('active',name===page);
  $('chapter').textContent=scene.chapter;
  $('runtime').textContent=still ? '' : '0:'+String(Math.floor(time)).padStart(2,'0')+' / 0:42';
  $('progress').style.display=still ? 'none' : 'flex';
  [...$('progress').children].forEach((s,i)=>s.classList.toggle('played',i<=index));
  $('subtitle').textContent=page==='outro' ? 'github.com/Sigurd-git/Harborleaf' :
    page==='cover' ? 'WebDAV  /  FTP(S)  /  SFTP' : scene.caption;
  if (scene.page) {
    const p=still ? 1 : ease(local/1.8);
    $('coast').style.transform='scale('+(1.045-.045*p).toFixed(4)+')';
  } else {
    $('category').textContent=scene.category;
    $('title').innerHTML=scene.title+period;
    $('description').textContent=scene.body;
    $('detail').textContent=scene.detail||'';
    $('source').textContent=scene.source;
    positionCamera(scene,local,Boolean(still));
  }
}
window.render=render;
async function loadStage() {
  const images=[...new Set(scenes.filter(s=>s.shot&&s.shot!=='finder').map(s=>s.shot))];
  await Promise.all(images.map(async name=>{
    const asset=new Image(); asset.src='gtk/'+language+'/'+name+'.png'; await asset.decode(); sources.set(name,asset);
  }));
  await Promise.all(['print/harbor-night.webp','native/finder-selected.png','native/app-icon.png'].map(async path=>{
    const art=new Image();art.src=path;await art.decode();
  }));
  const still=params.get('still');
  render(still ? stills[still] : Number(params.get('t')||0),still||'');
  await document.fonts.ready;
  window.ready=true;
}
loadStage().catch(error=>{window.failed=String(error);});

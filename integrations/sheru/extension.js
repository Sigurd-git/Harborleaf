// Sheru node projection for CloudMount's already-mounted local directories.
// The CLI is the only bridge to CloudMount's private session/control data.
import { copyFile, cp, lstat, mkdir, open, realpath, rename, stat } from "node:fs/promises";
import { randomUUID } from "node:crypto";
import path from "node:path";

const CLI = "/Applications/CloudMount.app/Contents/MacOS/cloudmountctl";
const MAX_CLI_READ_BYTES = 1_048_576;
const ACTIONS = new Set(["pin", "unpin", "evict", "sync"]);
const decoder = new TextDecoder();
let selectedMountID = null;

function fail(message) {
  throw new Error(`CloudMount: ${message}`);
}

function asMountID(value) {
  if (typeof value !== "string" || !/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(value)) {
    fail("invalid mount ID");
  }
  return value;
}

function relativePath(value, { allowEmpty = true } = {}) {
  if (typeof value !== "string" || value.includes("\0") || value.includes("\\") || value.startsWith("/")) {
    fail("invalid relative path");
  }
  const parts = value.split("/").filter(Boolean);
  if (parts.some((part) => part === "." || part === "..")) fail("path escapes the mounted directory");
  if (!allowEmpty && parts.length === 0) fail("a path is required");
  return parts.join("/");
}

function virtualPath(value) {
  if (typeof value !== "string" || value.includes("\0") || value.startsWith("/")) {
    fail("invalid node path");
  }
  const parts = value.split("/").filter(Boolean);
  if (parts.some((part) => part === "." || part === "..")) fail("path escapes the node");
  if (selectedMountID) return { kind: "mount", mountID: selectedMountID, path: relativePath(value) };
  if (parts.length === 0) return { kind: "root", path: "" };
  const mountID = asMountID(parts[0]);
  const childPath = relativePath(parts.slice(1).join("/"));
  return { kind: "mount", mountID, path: childPath };
}

function nodePath(mountID, relative = "") {
  return selectedMountID ? relative : `${mountID}/${relative}`;
}

async function cli(ctx, request) {
  const wire = `${JSON.stringify(request)}\n`;
  const result = await ctx.execBytes(CLI, [], { stdin: wire });
  let reply;
  try {
    reply = JSON.parse(decoder.decode(result.stdout));
  } catch {
    fail(`cloudmountctl returned invalid JSON (exit ${result.code})`);
  }
  if (result.code !== 0 || reply?.ok !== true) {
    const code = typeof reply?.error?.code === "string" && /^[a-zA-Z0-9_-]{1,48}$/.test(reply.error.code)
      ? reply.error.code : "cli_error";
    fail(`cloudmountctl failed (${code})`);
  }
  return reply.result;
}

function parseMounts(result) {
  if (!Array.isArray(result)) fail("list result must be an IntegrationMount array");
  const mounts = result.map((mount) => {
    const mountID = asMountID(mount.mountID);
    if (typeof mount.root !== "string" || !path.isAbsolute(mount.root) || /[\0\r\n]/.test(mount.root)) fail(`invalid mounted root for ${mountID}`);
    const resolvedMountPath = path.resolve(mount.root);
    if (resolvedMountPath === path.parse(resolvedMountPath).root || resolvedMountPath !== mount.root) fail(`invalid mounted root for ${mountID}`);
    return {
      mountID,
      name: path.basename(resolvedMountPath).replace(new RegExp(`-${mountID.slice(0, 6)}$`, "i"), "") || mountID,
      mountPath: resolvedMountPath,
      readOnly: Boolean(mount.readOnly),
      state: typeof mount.state === "string" ? mount.state : "unknown"
    };
  });
  if (mounts.length > 256 || new Set(mounts.map((mount) => mount.mountID.toLowerCase())).size !== mounts.length ||
      new Set(mounts.map((mount) => mount.mountPath)).size !== mounts.length ||
      mounts.some((mount) => mounts.some((other) => mount !== other && mount.mountPath.startsWith(other.mountPath + path.sep)))) {
    fail("ambiguous mounted roots");
  }
  return mounts;
}

async function mounted(ctx) {
  const result = await cli(ctx, { request: "list" });
  return parseMounts(result);
}

async function resolveMount(ctx, mountID) {
  const id = asMountID(mountID);
  const mount = (await mounted(ctx)).find((candidate) => candidate.mountID.toLowerCase() === id.toLowerCase());
  if (!mount) fail(`mount ${id} is not an active v2 mounted session`);
  return mount;
}

function displayState(mount) {
  const labels = { mounted: "已挂载" };
  const state = mount.state && mount.state !== "unknown" ? ` · ${labels[mount.state] ?? mount.state}` : "";
  return `${mount.name}${mount.readOnly ? " · 只读" : ""}${state}`;
}

function assertWritable(mount) {
  if (mount.readOnly) fail("mount is read-only");
}

function fsEntry(name, wirePath, isDir, size = null, modified = null) {
  return { name, path: `${wirePath}${isDir && wirePath && !wirePath.endsWith("/") ? "/" : ""}`, isDir, size, modified };
}

function mountPath(mount, relative) {
  const rel = relativePath(relative);
  const target = path.resolve(mount.mountPath, rel);
  if (target !== mount.mountPath && !target.startsWith(mount.mountPath + path.sep)) fail("path escapes the mounted directory");
  return target;
}

async function assertInsideMount(mount, target, allowMissingLeaf = false) {
  const root = await realpath(mount.mountPath);
  let checked = target;
  if (allowMissingLeaf) checked = path.dirname(target);
  const resolved = await realpath(checked);
  if (resolved !== root && !resolved.startsWith(root + path.sep)) fail("symlink escapes the mounted directory");
  return { root, resolved };
}

async function listPage(params, ctx) {
  const location = virtualPath(params.path ?? "");
  if (location.kind === "root") {
    const mounts = await mounted(ctx);
    const counts = new Map();
    for (const mount of mounts) counts.set(mount.name, (counts.get(mount.name) ?? 0) + 1);
    const entries = mounts.map((mount) => fsEntry(
      `${displayState(mount)}${counts.get(mount.name) > 1 ? ` · ${mount.mountID}` : ""}`,
      mount.mountID + "/", true));
    return { entries, nextCursor: null, total: entries.length };
  }

  const mount = await resolveMount(ctx, location.mountID);
  if (location.path === ".cloudmount-status.json") {
    fail("status projection is a file");
  }
  if (location.path === ".cloudmount-trash") {
    const result = await cli(ctx, { request: "trash-list", mountID: mount.mountID });
    if (!Array.isArray(result?.items)) fail("trash-list result must contain items");
    const entries = result.items.map((item) => {
      const id = asMountID(item.id);
      if (typeof item.originalPath !== "string" || typeof item.trashedPath !== "string" ||
          typeof item.deletedAt !== "string" || !Number.isSafeInteger(item.size) || item.size < 0 ||
          typeof item.isDirectory !== "boolean") fail("invalid trash receipt");
      return fsEntry(`${path.posix.basename(item.originalPath)} · 历史记录 · ${item.deletedAt}`, nodePath(mount.mountID, `.cloudmount-trash/${id}`), false, item.size, item.deletedAt);
    });
    return { entries, nextCursor: null, total: entries.length };
  }
  const result = await cli(ctx, { request: "list", mountID: mount.mountID, path: location.path });
  if (result?.mountID !== mount.mountID || result?.root !== mount.mountPath || !Array.isArray(result.items)) {
    fail("directory list response does not match the active mount");
  }
  if (relativePath(result.path) !== relativePath(location.path)) fail("mount returned a mismatched relative path");
  const entries = [];
  for (const item of result.items) {
    const itemPath = relativePath(item.path, { allowEmpty: false });
    const prefix = location.path ? `${location.path}/` : "";
    if (prefix && !itemPath.startsWith(prefix)) fail("directory list returned a path outside the requested directory");
    const childPath = itemPath.slice(prefix.length);
    if (!childPath || childPath.includes("/")) continue;
    if (!params.showHidden && childPath.startsWith(".")) continue;
    entries.push(fsEntry(childPath, nodePath(mount.mountID, itemPath),
      item.isDirectory === true, Number.isSafeInteger(item.size) ? item.size : null, null));
  }
  if (!location.path) {
    entries.push(fsEntry(".cloudmount-status.json", nodePath(mount.mountID, ".cloudmount-status.json"), false));
  }
  if (!location.path && !params.showHidden) {
    const trash = await cli(ctx, { request: "trash-list", mountID: mount.mountID });
    if (!Array.isArray(trash?.items)) fail("trash-list result must contain items");
    if (trash.items.length) entries.push(fsEntry(".cloudmount-trash", nodePath(mount.mountID, ".cloudmount-trash/"), true));
  }
  return { entries, nextCursor: null, total: entries.length };
}

async function readFile(params, ctx) {
  const location = virtualPath(params.path);
  if (location.kind !== "mount") fail("the node root is not a file");
  const mount = await resolveMount(ctx, location.mountID);
  if (location.path === ".cloudmount-status.json") {
    const status = await cli(ctx, { request: "status", mountID: mount.mountID });
    if (!status || status.mountID !== mount.mountID || status.root !== mount.mountPath) fail("status response does not match the active mount");
    const safeStatus = {
      online: status.online === true,
      paused: status.paused === true,
      initialized: status.initialized === true,
      identityBlocked: status.identityBlocked === true,
      readOnly: status.readOnly === true,
      queued: Number.isSafeInteger(status.queued) ? status.queued : 0,
      uploading: Number.isSafeInteger(status.uploading) ? status.uploading : 0,
      errors: Number.isSafeInteger(status.errors) ? status.errors : 0,
      conflicts: Number.isSafeInteger(status.conflicts) ? status.conflicts : 0,
      bytesUsed: Number.isSafeInteger(status.bytesUsed) ? status.bytesUsed : 0
    };
    return { encoding: "utf8", data: `${JSON.stringify(safeStatus, null, 2)}\n`, truncated: false };
  }
  if (location.path.startsWith(".cloudmount-trash/")) {
    const receiptID = asMountID(location.path.slice(".cloudmount-trash/".length));
    const trash = await cli(ctx, { request: "trash-list", mountID: mount.mountID });
    const item = trash?.items?.find((candidate) => candidate.id.toLowerCase() === receiptID.toLowerCase());
    if (!item) fail("trash receipt not found");
    return { encoding: "utf8", data: `${JSON.stringify(item, null, 2)}\n`, truncated: false };
  }
  const rel = relativePath(location.path, { allowEmpty: false });
  const target = mountPath(mount, rel);
  await assertInsideMount(mount, target);
  const info = await stat(target);
  if (info.isDirectory()) fail("cannot read a directory");
  const maxBytes = Math.max(0, Math.min(Number(params.maxBytes) || MAX_CLI_READ_BYTES, MAX_CLI_READ_BYTES));
  const handle = await open(target, "r");
  const buffer = Buffer.alloc(maxBytes);
  let bytesRead;
  try {
    ({ bytesRead } = await handle.read(buffer, 0, maxBytes, 0));
  } finally {
    await handle.close();
  }
  const slice = buffer.subarray(0, bytesRead);
  const truncated = info.size > bytesRead;
  const text = decoder.decode(slice);
  if (Buffer.from(text, "utf8").equals(slice)) return { encoding: "utf8", data: text, truncated };
  return { encoding: "base64", data: slice.toString("base64"), truncated };
}

function commandDescriptors(location) {
  if (location.kind !== "mount") return [];
  if (location.path.startsWith(".cloudmount-trash/")) {
    return [{ id: "cloudmount.restore", title: "恢复到原位置", args: { type: "object", properties: { operationID: { type: "string" }, trashID: { type: "string" } } } }];
  }
  const commands = [
    { id: "cloudmount.pin", title: "使离线可用", args: { type: "object", properties: {} } },
    { id: "cloudmount.unpin", title: "仅在线", args: { type: "object", properties: {} } },
    { id: "cloudmount.evict", title: "释放本地空间", args: { type: "object", properties: {} } },
    { id: "cloudmount.sync", title: "立即同步", args: { type: "object", properties: {} } }
  ];
  return commands;
}

function pathForCommand(location) {
  return relativePath(location.path);
}

async function invokeCommand(params, ctx) {
  const location = virtualPath(params.path);
  if (location.kind !== "mount") fail("command requires a mounted connection");
  const mount = await resolveMount(ctx, location.mountID);
  if (params.command === "cloudmount.restore") {
    const args = params.args ?? {};
    if (args.operationID && args.trashID) fail("supply either operationID or trashID, not both");
    const receiptID = asMountID(args.operationID || args.trashID || location.path.split("/").at(-1));
    if (!location.path.startsWith(".cloudmount-trash/")) fail("restore is available only for a CloudMount trash receipt");
    const trash = await cli(ctx, { request: "trash-list", mountID: mount.mountID });
    if (!Array.isArray(trash?.items) || !trash.items.some((item) => item.id.toLowerCase() === receiptID.toLowerCase())) fail("trash receipt not found");
    await cli(ctx, { request: "restore", mountID: mount.mountID, operationID: receiptID });
    return { ok: true, message: "已恢复", changedPath: nodePath(mount.mountID) };
  }
  const action = String(params.command ?? "").replace(/^cloudmount\./, "");
  if (!ACTIONS.has(action)) fail(`unknown command ${params.command}`);
  const rel = pathForCommand(location);
  await cli(ctx, { request: "action", mountID: mount.mountID, path: rel, action });
  return { ok: true, message: "CloudMount 操作已提交", changedPath: nodePath(mount.mountID, rel) };
}

async function fsMkdir(params, ctx) {
  const location = virtualPath(params.dir);
  if (location.kind !== "mount") fail("choose a mounted connection first");
  const mount = await resolveMount(ctx, location.mountID);
  assertWritable(mount);
  const name = safeName(params.name);
  const parent = mountPath(mount, location.path);
  await assertInsideMount(mount, parent);
  await mkdir(path.join(parent, name));
  return { path: nodePath(mount.mountID, relativePath([location.path, name].filter(Boolean).join("/")) + "/") };
}

function safeName(value) {
  if (typeof value !== "string" || !value || value === "." || value === ".." || value.includes("/") || value.includes("\\") || value.includes("\0")) fail("invalid file name");
  return value;
}

async function fsCreateFile(params, ctx) {
  const location = virtualPath(params.dir);
  if (location.kind !== "mount") fail("choose a mounted connection first");
  const mount = await resolveMount(ctx, location.mountID);
  assertWritable(mount);
  const name = safeName(params.name);
  const parent = mountPath(mount, location.path);
  await assertInsideMount(mount, parent);
  const target = path.join(parent, name);
  const handle = await open(target, "wx", 0o600);
  await handle.close();
  return { path: nodePath(mount.mountID, relativePath([location.path, name].filter(Boolean).join("/"))) };
}

async function fsRename(params, ctx) {
  const location = virtualPath(params.path);
  if (location.kind !== "mount") fail("choose a mounted file first");
  const mount = await resolveMount(ctx, location.mountID);
  assertWritable(mount);
  const rel = pathForCommand(location);
  const source = mountPath(mount, rel);
  await assertInsideMount(mount, source);
  const target = path.join(path.dirname(source), safeName(params.newName));
  await assertInsideMount(mount, target, true);
  await rename(source, target);
  const next = relativePath(path.posix.join(path.posix.dirname(rel), params.newName));
  return { path: nodePath(mount.mountID, next) };
}

async function fsMove(params, ctx) {
  const sourceLocation = virtualPath(params.path);
  const targetLocation = virtualPath(params.dir);
  if (sourceLocation.kind !== "mount" || targetLocation.kind !== "mount" || sourceLocation.mountID !== targetLocation.mountID) fail("move must stay within one CloudMount connection");
  const mount = await resolveMount(ctx, sourceLocation.mountID);
  assertWritable(mount);
  const source = mountPath(mount, pathForCommand(sourceLocation));
  const destinationDir = mountPath(mount, targetLocation.path);
  await assertInsideMount(mount, source);
  await assertInsideMount(mount, destinationDir);
  const destination = path.join(destinationDir, path.basename(source));
  await assertInsideMount(mount, destination, true);
  await rename(source, destination);
  const next = relativePath([targetLocation.path, path.basename(source)].filter(Boolean).join("/"));
  return { path: nodePath(mount.mountID, next) };
}

async function fsCopy(params, ctx) {
  const sourceLocation = virtualPath(params.path);
  const targetLocation = virtualPath(params.dir);
  if (sourceLocation.kind !== "mount" || targetLocation.kind !== "mount" || sourceLocation.mountID !== targetLocation.mountID) fail("copy must stay within one CloudMount connection");
  const mount = await resolveMount(ctx, sourceLocation.mountID);
  assertWritable(mount);
  const source = mountPath(mount, pathForCommand(sourceLocation));
  const destinationDir = mountPath(mount, targetLocation.path);
  await assertInsideMount(mount, source);
  await assertInsideMount(mount, destinationDir);
  const destination = path.join(destinationDir, path.basename(source));
  await assertInsideMount(mount, destination, true);
  if ((await stat(source)).isDirectory()) await cp(source, destination, { errorOnExist: true, force: false, recursive: true });
  else await copyFile(source, destination, 1);
  const next = relativePath([targetLocation.path, path.basename(source)].filter(Boolean).join("/"));
  return { path: nodePath(mount.mountID, next) };
}

async function fsDuplicate(params, ctx) {
  const location = virtualPath(params.path);
  if (location.kind !== "mount") fail("choose a mounted file first");
  const mount = await resolveMount(ctx, location.mountID);
  assertWritable(mount);
  const source = mountPath(mount, pathForCommand(location));
  await assertInsideMount(mount, source);
  const base = path.basename(source);
  const extension = path.extname(base);
  const stem = extension ? base.slice(0, -extension.length) : base;
  let candidate = path.join(path.dirname(source), `${stem} copy${extension}`);
  for (let index = 2; ; index += 1) {
    try { await lstat(candidate); candidate = path.join(path.dirname(source), `${stem} copy ${index}${extension}`); }
    catch (error) { if (error.code === "ENOENT") break; throw error; }
  }
  await assertInsideMount(mount, candidate, true);
  if ((await stat(source)).isDirectory()) await cp(source, candidate, { errorOnExist: true, force: false, recursive: true });
  else await copyFile(source, candidate, 1);
  return { path: nodePath(mount.mountID, relativePath(path.relative(mount.mountPath, candidate))) };
}

async function fsDelete(params, ctx) {
  const location = virtualPath(params.path);
  if (location.kind !== "mount") fail("choose a mounted item first");
  const mount = await resolveMount(ctx, location.mountID);
  assertWritable(mount);
  const relative = pathForCommand(location);
  if (!relative) fail("the mount root cannot be deleted");
  if (relative === ".cloudmount-status.json" || relative === ".cloudmount-trash" || relative.startsWith(".cloudmount-trash/")) {
    fail("Sheru virtual entries cannot be deleted as mounted files");
  }
  const operationID = randomUUID();
  await cli(ctx, { request: "action", mountID: mount.mountID, path: relative, action: "delete", operationID });
  const parent = path.posix.dirname(relative);
  return { path: nodePath(mount.mountID, parent === "." ? "" : `${parent}/`) };
}

async function fsUpload(params, ctx) {
  const location = virtualPath(params.dir);
  if (location.kind !== "mount") fail("choose a mounted destination first");
  const mount = await resolveMount(ctx, location.mountID);
  assertWritable(mount);
  const source = params.srcPath;
  if (typeof source !== "string" || !path.isAbsolute(source)) fail("upload source must be a local file path");
  const destinationDir = mountPath(mount, location.path);
  await assertInsideMount(mount, destinationDir);
  const destination = path.join(destinationDir, safeName(params.name || path.basename(source)));
  await assertInsideMount(mount, destination, true);
  await copyFile(source, destination, 1);
  return { path: nodePath(mount.mountID, relativePath([location.path, path.basename(destination)].filter(Boolean).join("/"))) };
}

export default {
  node: {
    init(params) {
      // Sheru 0.1.17 removes fs capabilities from enumerating discovery roots.
      // manifest.json disables enumeration so this singleton keeps its fs service;
      // its empty path lists all connections and is a sidebar navigation target.
      // Keep deviceId routing for existing per-mount locations, but do not
      // advertise those as additional sidebar nodes or poll nodes.changed.
      const deviceID = params.params?.deviceId;
      selectedMountID = deviceID ? asMountID(deviceID) : null;
    },
    fs: {
      list: listPage,
      read: readFile,
      mkdir: fsMkdir,
      createFile: fsCreateFile,
      rename: fsRename,
      duplicate: fsDuplicate,
      move: fsMove,
      copy: fsCopy,
      delete: fsDelete,
      upload: fsUpload
    },
    commands: {
      list(params) {
        return { commands: commandDescriptors(virtualPath(params.path ?? "")) };
      },
      invoke(params, ctx) {
        return invokeCommand(params, ctx);
      }
    }
  }
};

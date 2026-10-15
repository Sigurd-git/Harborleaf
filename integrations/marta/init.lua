-- Marta API 2.2; all path validation and operations belong to the native module.
local PLUGIN_ID = "com.sigurd.cloudmount"
local STATUS_ID = PLUGIN_ID .. ".selection.status"
local MENU_LIFETIME_SECONDS = 30
local native = require("libcloudmount")

marta.plugin {
    id = PLUGIN_ID,
    name = "CloudMount",
    apiVersion = "2.2",
}

local actions = {
    { id = "pin", name = "使离线可用" },
    { id = "unpin", name = "仅在线" },
    { id = "evict", name = "释放本地空间" },
    { id = "delete", name = "永久删除" },
    { id = "sync", name = "立即同步" },
    { id = "status", name = "查看同步状态" },
}

local weakContexts = {}
local menuSelections = {}

local function paneKey(pane)
    -- Pane IDs may be shared within a window; distinguish its tabs too.
    return #pane.id .. ":" .. pane.id .. ":" .. tostring(pane.tabIndex)
end

local function localPaths(context, forFolder)
    local model = context.activePane.model
    local files
    if forFolder then
        if not model.folder then return nil end
        files = { model.folder }
    else
        files = model.activeFiles
    end
    if #files == 0 then return nil end

    local paths = {}
    for _, file in ipairs(files) do
        if file.isLocal ~= true then return nil end
        local rawPath = file.path.rawValue
        if type(rawPath) ~= "string" or rawPath == "" then return nil end
        paths[#paths + 1] = rawPath
    end
    return paths
end

local function selection(context, forFolder)
    local paths = localPaths(context, forFolder)
    if not paths then return nil end
    local state = native.selection(paths)
    if not state.valid then return nil end
    return state, paths
end

local function samePaths(left, right)
    if not left or not right or #left ~= #right then return false end
    for index, path in ipairs(left) do
        if path ~= right[index] then return false end
    end
    return true
end

local function operationSelection(context, forFolder)
    local paths = localPaths(context, forFolder)
    local key = paneKey(context.activePane)
    local snapshot = menuSelections[key]
    if snapshot then
        -- Consume even a rejected snapshot, so a later Action Panel invocation
        -- can use its live selection. Never fall through on this invocation.
        menuSelections[key] = nil
        local age = os.time() - snapshot.openedAt
        if age < 0 or age >= MENU_LIFETIME_SECONDS or snapshot.forFolder ~= forFolder
                or not samePaths(snapshot.paths, paths) then
            native.alert("CloudMount 菜单已失效",
                "选择或当前文件夹已变化，或菜单已超过 30 秒。请重新打开菜单后操作；本次未执行任何操作。",
                "warning")
            return nil
        end
        paths = snapshot.paths
    end
    if not paths then return nil end
    local state = native.selection(paths)
    if not state.valid then return nil end
    if snapshot and state.identity ~= snapshot.identity then
        native.alert("CloudMount 连接已改变", "挂载已卸载或重新连接，请重新打开菜单后操作。本次未执行任何操作。", "warning")
        return nil
    end
    return state, paths
end

local function canApply(actionID, state, forFolder)
    if not state then return false end
    if actionID == "status" then return true end
    if state.readOnly or state.busy then return false end
    if actionID == "delete" then
        return not forFolder and not state.rootSelected
    end
    return true
end

local function updateStatus(context)
    local pane = context.activePane
    local state = selection(context, false)
    if state then
        pane.view:addStatusText(state.summary, STATUS_ID, "middle")
    else
        pane.view:removeStatusText(STATUS_ID)
    end
end

local function track(context)
    weakContexts[paneKey(context.activePane)] = context:toWeak()
    updateStatus(context)
end

local function registerAction(definition, forFolder)
    local actionID = definition.id
    local localID = (forFolder and "folder." or "") .. actionID
    marta.action {
        id = localID,
        name = (forFolder and "当前文件夹：" or "") .. definition.name,
        menuName = definition.name,
        isApplicable = function(context)
            return canApply(actionID, selection(context, forFolder), forFolder)
        end,
        apply = function(context)
            local state, paths = operationSelection(context, forFolder)
            if not canApply(actionID, state, forFolder) then return end
            track(context)
            if actionID == "status" then
                native.alert(state.summary, state.details, "informational")
            elseif native.perform(actionID, paths, context.window.nsWindow, state.identity) then
                native.refresh()
            end
        end,
    }
end

for _, definition in ipairs(actions) do
    registerAction(definition, false)
    if definition.id ~= "delete" then
        registerAction(definition, true)
    end
end

local function menuItems(context, forFolder)
    local state, paths = selection(context, forFolder)
    if not state then return {} end
    local key = paneKey(context.activePane)
    menuSelections[key] = { paths = paths, identity = state.identity, openedAt = os.time(), forFolder = forFolder }
    track(context)
    local items = {}
    for _, definition in ipairs(actions) do
        if canApply(definition.id, state, forFolder) then
            items[#items + 1] = {
                actionId = PLUGIN_ID .. "." .. (forFolder and "folder." or "") .. definition.id,
                category = "misc",
            }
        end
    end
    return items
end

marta.contextMenuItemProvider {
    forFiles = function(context) return menuItems(context, false) end,
    forFolder = function(context) return menuItems(context, true) end,
}

marta.listModelHandler {
    locationChanged = track,
    modelReloaded = track,
    modelUpdated = track,
}

native.watch(function()
    for key, weak in pairs(weakContexts) do
        local context = weak:toActionContext()
        if context then
            updateStatus(context)
        else
            weakContexts[key] = nil
            menuSelections[key] = nil
        end
    end
end)

-- Initial asynchronous cache refresh; model/watch callbacks never request IO.
native.refresh()

#!/usr/bin/env python3
"""Run the actual init.lua in isolated Lua 5.4 VMs with in-memory host mocks.

Run from any directory:
    uv run --no-project --with lupa python /absolute/path/to/plugin-tests.py

This exercises the Lua contract only. It never loads libharborleaf.so, starts a
GUI/CLI process, accesses mounts, or substitutes for Swift runtime/GUI tests.
"""

from pathlib import Path
import unittest

from lupa.lua54 import LuaRuntime


PLUGIN_SOURCE = Path(__file__).with_name("init.lua").read_text(encoding="utf-8")

FIXTURE = r'''
local pluginID = "com.sigurd.harborleaf"
ROOT = "/fixture/Harborleaf/Test mount"
A, B, FOLDER = ROOT .. "/a", ROOT .. "/b", ROOT .. "/folder"
fixture = {
    now = 1000,
    identity = "70F4CA3C-9EC0-4FD1-9EB6-7C3C7CD40107|1:2",
    valid = true, readOnly = false, busy = false, accepted = true,
    allowed = {[ROOT] = true, [A] = true, [B] = true, [FOLDER] = true},
    calls = {}, queries = {}, alerts = {}, refreshes = 0, watches = 0,
}
-- The plugin can read deterministic wall time, but cannot use a shell or IO.
os = {time = function() return fixture.now end}
io = nil

local function copy(values)
    local result = {}
    for i, value in ipairs(values) do result[i] = value end
    return result
end

function assertList(actual, expected)
    assert(#actual == #expected, "array length: " .. #actual .. " ~= " .. #expected)
    for i, value in ipairs(expected) do
        assert(actual[i] == value, "array item " .. i .. ": " .. tostring(actual[i]) .. " ~= " .. tostring(value))
    end
end

local native = {}
function native.selection(paths)
    fixture.queries[#fixture.queries + 1] = copy(paths)
    local valid, root = fixture.valid and #paths > 0 and #paths <= 256, false
    for _, path in ipairs(paths) do
        valid = valid and fixture.allowed[path] == true
        root = root or path == ROOT
    end
    return {
        valid = valid, readOnly = fixture.readOnly, busy = fixture.busy,
        rootSelected = root, count = #paths, identity = fixture.identity,
        summary = "Harborleaf · " .. table.concat(paths, " | "),
        details = "缓存详情：" .. table.concat(paths, "\n"),
    }
end

function native.perform(...)
    local args = table.pack(...)
    assert(args.n == 4, "perform requires exactly four arguments")
    assert(args[4] == fixture.identity, "perform must receive the selected mount identity")
    fixture.calls[#fixture.calls + 1] = {
        action = args[1], paths = copy(args[2]), window = args[3],
        identity = args[4], argc = args.n,
    }
    return fixture.accepted
end

function native.refresh() fixture.refreshes = fixture.refreshes + 1 end
function native.alert(...) fixture.alerts[#fixture.alerts + 1] = table.pack(...) end
function native.watch(callback)
    fixture.watches = fixture.watches + 1
    assert(fixture.watches == 1, "only one global watcher is allowed")
    fixture.callback = callback
end
package.preload.libharborleaf = function() return native end

actions = {}
marta = {
    plugin = function(declaration) fixture.plugin = declaration end,
    action = function(declaration)
        assert(not actions[declaration.id], "duplicate action ID")
        actions[declaration.id] = declaration
    end,
    contextMenuItemProvider = function(provider) menu = provider end,
    listModelHandler = function(handler) handlers = handler end,
}

function file(path, isLocal)
    return {isLocal = isLocal ~= false, path = {rawValue = path}}
end

function context(id, tab)
    local view = {adds = 0, removes = 0}
    function view:addStatusText(text, messageID, position)
        assert(messageID == pluginID .. ".selection.status", "unstable status message ID")
        assert(position == "middle", "status must not hide other status bar items")
        self.text = text
        self.adds = self.adds + 1
    end
    function view:removeStatusText(messageID)
        assert(messageID == pluginID .. ".selection.status")
        self.text = nil
        self.removes = self.removes + 1
    end
    local result = {
        activePane = {
            id = id or "window", tabIndex = tab or 0, view = view,
            model = {activeFiles = {file(A)}, folder = file(FOLDER)},
        },
        window = {nsWindow = {}},
    }
    function result:toWeak()
        local weak = setmetatable({self}, {__mode = "v"})
        return {toActionContext = function() return weak[1] end}
    end
    -- Reading a file list is allowed; initiating list IO is not.
    result.activePane.model.refresh = function() error("unexpected list refresh") end
    result.activePane.model.load = function() error("unexpected list navigation") end
    return result
end

function menuIDs(ctx, forFolder)
    local entries = forFolder and menu.forFolder(ctx) or menu.forFiles(ctx)
    local result = {}
    for _, entry in ipairs(entries) do
        assert(entry.category == "misc")
        assert(entry.actionId:sub(1, #pluginID + 1) == pluginID .. ".", "menu requires a complete action ID")
        local id = entry.actionId:sub(#pluginID + 2)
        assert(actions[id], "unregistered menu action: " .. entry.actionId)
        result[#result + 1] = id
    end
    return result
end

function assertRefused(id, ctx)
    local calls, alerts, refreshes = #fixture.calls, #fixture.alerts, fixture.refreshes
    actions[id].apply(ctx)
    assert(#fixture.calls == calls and fixture.refreshes == refreshes, "rejected selection caused an operation or refresh")
    assert(#fixture.alerts == alerts + 1 and fixture.alerts[#fixture.alerts][3] == "warning", "rejection needs a warning")
end
'''


LUA_TESTS = {
    "registration_and_unique_names": r'''
        assert(fixture.plugin.id == "com.sigurd.harborleaf" and fixture.plugin.apiVersion == "2.2")
        assert(fixture.watches == 1 and fixture.refreshes == 1)
        local count, names = 0, {}
        for id, action in pairs(actions) do
            count = count + 1
            assert(not names[action.name], "duplicate Action Panel name")
            names[action.name] = true
            assert(action.name == (id:match("^folder%.") and "当前文件夹：" or "") .. action.menuName)
        end
        assert(count == 11 and actions["folder.delete"] == nil)
    ''',
    "complete_file_and_folder_menu_ids": r'''
        local c = context()
        assertList(menuIDs(c, false), {"pin", "unpin", "evict", "delete", "sync", "status"})
        assertList(menuIDs(c, true), {"folder.pin", "folder.unpin", "folder.evict", "folder.sync", "folder.status"})
    ''',
    "read_only_filters_menus_and_blocks_writes": r'''
        local c = context()
        fixture.readOnly = true
        assertList(menuIDs(c, false), {"status"})
        assertList(menuIDs(c, true), {"folder.status"})
        for id, action in pairs(actions) do
            local status = id == "status" or id == "folder.status"
            assert(action.isApplicable(c) == status, id)
            if not status then action.apply(c) end
        end
        assert(#fixture.calls == 0 and fixture.refreshes == 1)
    ''',
    "busy_filters_menus_and_blocks_writes": r'''
        local c = context()
        fixture.busy = true
        assertList(menuIDs(c, false), {"status"})
        assertList(menuIDs(c, true), {"folder.status"})
        for id, action in pairs(actions) do
            local status = id == "status" or id == "folder.status"
            assert(action.isApplicable(c) == status, id)
            if not status then action.apply(c) end
        end
        assert(#fixture.calls == 0)
    ''',
    "root_filters_delete_only": r'''
        local c = context()
        c.activePane.model.activeFiles = {file(ROOT)}
        c.activePane.model.folder = file(ROOT)
        assertList(menuIDs(c, false), {"pin", "unpin", "evict", "sync", "status"})
        assertList(menuIDs(c, true), {"folder.pin", "folder.unpin", "folder.evict", "folder.sync", "folder.status"})
        for id, action in pairs(actions) do assert(action.isApplicable(c) == (id ~= "delete"), id) end
        menu.forFiles(c)
        actions.delete.apply(c)
        assert(#fixture.calls == 0)
    ''',
    "read_only_root_keeps_status_only": r'''
        local c = context()
        fixture.readOnly = true
        c.activePane.model.activeFiles = {file(ROOT), file(A)}
        c.activePane.model.folder = file(ROOT)
        assertList(menuIDs(c, false), {"status"})
        assertList(menuIDs(c, true), {"folder.status"})
    ''',
    "nonlocal_member_rejects_whole_group_before_native_query": r'''
        local c = context()
        c.activePane.model.activeFiles = {file(A), file(B, false)}
        assertList(menuIDs(c, false), {})
        assert(#fixture.queries == 0)
        c.activePane.model.folder = file(FOLDER, false)
        assertList(menuIDs(c, true), {})
        assert(#fixture.queries == 0)
    ''',
    "invalid_native_or_mixed_selection_has_no_menu": r'''
        local c = context()
        c.activePane.model.activeFiles = {file(A), file("/ordinary/file")}
        assertList(menuIDs(c, false), {})
        assertList(fixture.queries[1], {A, "/ordinary/file"})
        c.activePane.model.activeFiles = {file(A)}
        fixture.valid = false
        assertList(menuIDs(c, false), {})
        assertList(menuIDs(c, true), {})
        for _, action in pairs(actions) do assert(not action.isApplicable(c)) end
    ''',
    "empty_selection_and_missing_folder_have_no_fallback": r'''
        local c = context()
        c.activePane.model.activeFiles = {}
        c.activePane.model.currentFile = file(A)
        c.activePane.model.folder = nil
        assertList(menuIDs(c, false), {})
        assertList(menuIDs(c, true), {})
        assert(#fixture.queries == 0)
    ''',
    "all_file_operations_route_exactly_four_arguments": r'''
        local c = context()
        c.activePane.model.activeFiles = {file(A), file(B)}
        for _, id in ipairs({"pin", "unpin", "evict", "sync", "delete"}) do
            menu.forFiles(c)
            actions[id].apply(c)
            local call = fixture.calls[#fixture.calls]
            assert(call.action == id and call.argc == 4 and call.identity == fixture.identity)
            assert(rawequal(call.window, c.window.nsWindow))
            assertList(call.paths, {A, B})
        end
        assert(#fixture.calls == 5 and fixture.refreshes == 6)
    ''',
    "all_folder_operations_use_folder_not_selection": r'''
        local c = context()
        for _, id in ipairs({"pin", "unpin", "evict", "sync"}) do
            menu.forFolder(c)
            actions["folder." .. id].apply(c)
            local call = fixture.calls[#fixture.calls]
            assert(call.action == id and call.identity == fixture.identity and call.argc == 4)
            assert(rawequal(call.window, c.window.nsWindow))
            assertList(call.paths, {FOLDER})
        end
        assert(#fixture.calls == 4 and fixture.refreshes == 5)
    ''',
    "raw_unicode_and_shell_metacharacters_are_not_rewritten": r'''
        local c = context()
        local raw = ROOT .. "/中文 name '$() ; [sample].txt"
        fixture.allowed[raw] = true
        c.activePane.model.activeFiles = {file(raw)}
        menu.forFiles(c)
        actions.pin.apply(c)
        assertList(fixture.calls[1].paths, {raw})
    ''',
    "status_alert_is_cached_and_uses_correct_scope": r'''
        local c = context()
        fixture.readOnly, fixture.busy = true, true
        menu.forFiles(c)
        actions.status.apply(c)
        menu.forFolder(c)
        actions["folder.status"].apply(c)
        assert(#fixture.alerts == 2 and #fixture.calls == 0 and fixture.refreshes == 1)
        assertList(fixture.alerts[1], {"Harborleaf · " .. A, "缓存详情：" .. A, "informational"})
        assertList(fixture.alerts[2], {"Harborleaf · " .. FOLDER, "缓存详情：" .. FOLDER, "informational"})
    ''',
    "action_panel_without_snapshot_uses_live_paths_and_identity": r'''
        local c = context()
        c.activePane.model.activeFiles = {file(B)}
        fixture.identity = "NEW-MOUNT|5:6"
        actions.pin.apply(c)
        assertList(fixture.calls[1].paths, {B})
        assert(fixture.calls[1].identity == "NEW-MOUNT|5:6")
    ''',
    "unchanged_menu_is_valid_at_29_seconds": r'''
        local c = context()
        menu.forFiles(c)
        fixture.now = fixture.now + 29
        actions.delete.apply(c)
        assert(#fixture.calls == 1 and #fixture.alerts == 0)
    ''',
    "menu_expires_at_30_seconds_and_later": r'''
        for _, age in ipairs({30, 31, 300}) do
            local c = context("expiry-" .. age)
            menu.forFiles(c)
            fixture.now = fixture.now + age
            assertRefused("delete", c)
        end
    ''',
    "clock_rollback_rejects_menu": r'''
        local c = context()
        menu.forFiles(c)
        fixture.now = fixture.now - 1
        assertRefused("pin", c)
    ''',
    "path_change_is_not_a_new_operation_target": r'''
        local c = context()
        menu.forFiles(c)
        c.activePane.model.activeFiles[1].path.rawValue = B
        assertRefused("delete", c)
        -- A fresh explicit Action Panel invocation can use the new target.
        actions.pin.apply(c)
        assertList(fixture.calls[1].paths, {B})
    ''',
    "order_and_count_changes_reject_menu": r'''
        local c = context()
        c.activePane.model.activeFiles = {file(A), file(B)}
        menu.forFiles(c)
        c.activePane.model.activeFiles = {file(B), file(A)}
        assertRefused("pin", c)
        menu.forFiles(c)
        c.activePane.model.activeFiles = {file(B)}
        assertRefused("evict", c)
    ''',
    "folder_path_change_and_scope_switch_reject_menu": r'''
        local c = context()
        menu.forFolder(c)
        c.activePane.model.folder = file(ROOT)
        assertRefused("folder.pin", c)
        menu.forFiles(c)
        assertRefused("folder.sync", c)
        menu.forFolder(c)
        assertRefused("pin", c)
    ''',
    "same_path_new_generation_rejects_every_menu_action": r'''
        for _, id in ipairs({"pin", "unpin", "evict", "delete", "sync", "status"}) do
            local c = context("generation-" .. id)
            fixture.identity = "SAME-MOUNT|1:2"
            menu.forFiles(c)
            fixture.identity = "SAME-MOUNT|3:4"
            assertRefused(id, c)
            assert(c.activePane.model.activeFiles[1].path.rawValue == A)
        end
    ''',
    "same_path_new_mount_id_rejects_file_and_folder_actions": r'''
        local c = context()
        fixture.identity = "OLD-MOUNT|1:2"
        menu.forFiles(c)
        fixture.identity = "NEW-MOUNT|1:2"
        assertRefused("delete", c)
        menu.forFolder(c)
        fixture.identity = "THIRD-MOUNT|1:2"
        assertRefused("folder.pin", c)
    ''',
    "status_action_cannot_bypass_pending_menu_selection": r'''
        local c = context()
        menu.forFiles(c)
        c.activePane.model.activeFiles = {file(B)}
        assertRefused("status", c)
        actions.status.apply(c)
        assert(fixture.alerts[#fixture.alerts][1] == "Harborleaf · " .. B)
        assert(#fixture.calls == 0)
    ''',
    "cache_permissions_are_rechecked_after_menu_open": r'''
        local c = context()
        menu.forFiles(c)
        fixture.readOnly = true
        actions.pin.apply(c)
        fixture.readOnly = false
        menu.forFiles(c)
        fixture.busy = true
        actions.delete.apply(c)
        fixture.busy = false
        menu.forFiles(c)
        fixture.valid = false
        actions.sync.apply(c)
        assert(#fixture.calls == 0 and fixture.refreshes == 1)
    ''',
    "cancelled_or_rejected_native_operation_does_not_refresh": r'''
        local c = context()
        fixture.accepted = false
        menu.forFiles(c)
        actions.delete.apply(c)
        assert(#fixture.calls == 1 and fixture.refreshes == 1 and #fixture.alerts == 0)
    ''',
    "live_status_callbacks_preserve_menu_snapshot_and_do_not_refresh": r'''
        local c = context()
        menu.forFiles(c)
        c.activePane.model.activeFiles = {file(B)}
        handlers.locationChanged(c)
        handlers.modelReloaded(c)
        handlers.modelUpdated(c)
        fixture.callback()
        assert(c.activePane.view.text == "Harborleaf · " .. B)
        assert(fixture.refreshes == 1 and #fixture.calls == 0)
        assertRefused("delete", c)
    ''',
    "ordinary_directory_removes_previous_status": r'''
        local c = context()
        handlers.modelUpdated(c)
        assert(c.activePane.view.text ~= nil)
        c.activePane.model.activeFiles = {file("/ordinary/file")}
        handlers.locationChanged(c)
        fixture.callback()
        assert(c.activePane.view.text == nil and c.activePane.view.removes >= 2)
        assert(fixture.refreshes == 1 and #fixture.calls == 0)
    ''',
    "tabs_with_shared_pane_id_keep_independent_snapshots": r'''
        local first, second = context("shared-window", 0), context("shared-window", 1)
        second.activePane.model.activeFiles = {file(B)}
        menu.forFiles(first)
        menu.forFiles(second)
        first.activePane.model.activeFiles = {file(B)}
        actions.pin.apply(second)
        assertList(fixture.calls[1].paths, {B})
        assert(rawequal(fixture.calls[1].window, second.window.nsWindow))
        assertRefused("pin", first)
        local firstAdds, secondAdds = first.activePane.view.adds, second.activePane.view.adds
        fixture.callback()
        assert(first.activePane.view.adds == firstAdds + 1 and second.activePane.view.adds == secondAdds + 1)
    ''',
    "closed_weak_context_and_its_menu_snapshot_are_collected": r'''
        local view, weak
        do
            local ephemeral = context("reused-pane", 0)
            menu.forFiles(ephemeral)
            view = ephemeral.activePane.view
            weak = ephemeral:toWeak()
        end
        collectgarbage("collect")
        collectgarbage("collect")
        assert(weak:toActionContext() == nil, "plugin retained a strong context")
        local adds = view.adds
        fixture.callback()
        fixture.callback()
        assert(view.adds == adds and fixture.refreshes == 1)
        local replacement = context("reused-pane", 0)
        replacement.activePane.model.activeFiles = {file(B)}
        actions.pin.apply(replacement)
        assertList(fixture.calls[1].paths, {B})
    ''',
    "multiple_weak_panes_query_only_their_own_selection": r'''
        local first, second = context("shared-window", 0), context("shared-window", 1)
        first.activePane.model.activeFiles = {}
        for i = 1, 256 do
            local path = ROOT .. "/bulk-" .. i
            fixture.allowed[path] = true
            first.activePane.model.activeFiles[i] = file(path)
        end
        second.activePane.model.activeFiles = {file(B)}
        handlers.modelUpdated(first)
        handlers.modelUpdated(second)
        fixture.queries = {}
        fixture.callback()
        assert(#fixture.queries == 2)
        local lengths = {#fixture.queries[1], #fixture.queries[2]}
        table.sort(lengths)
        assertList(lengths, {1, 256})
        assert(fixture.refreshes == 1 and #fixture.calls == 0)
    ''',
}


class PluginContractTests(unittest.TestCase):
    def setUp(self):
        self.lua = LuaRuntime(unpack_returned_tuples=True)
        self.lua.execute(FIXTURE, name="@marta-test-fixture")
        # Loading the real source also checks its Lua 5.4 syntax for each VM.
        self.lua.execute(PLUGIN_SOURCE, name="@integrations/marta/init.lua")


def contract_test(script):
    def run(self):
        self.lua.execute(script, name="@" + self._testMethodName)

    return run


for test_name, script in LUA_TESTS.items():
    setattr(PluginContractTests, "test_" + test_name, contract_test(script))


if __name__ == "__main__":
    unittest.main(verbosity=2)

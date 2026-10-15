import Foundation

@main
struct MartaRuntimeTests {
    static func main() throws {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("CloudMount-Marta-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: work) }
        let child = work.appendingPathComponent("ignore-term")
        try Data("#!/bin/sh\ntrap '' TERM\nwhile :; do :; done\n".utf8).write(to: child)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: child.path)
        let start = ProcessInfo.processInfo.systemUptime
        do {
            _ = try MartaCLI.call(["request": "list"], timeoutSeconds: 0.1, launchPath: child.path)
            fatalError("A non-responsive child must time out")
        } catch MartaCLIError.uncertain {}
        precondition(ProcessInfo.processInfo.systemUptime - start < 1, "Hard deadline must terminate only the test child")

        let lua = luaL_newstate()!
        luaL_openlibs(lua)
        _ = luaopen_libcloudmount(lua); lua_setglobal(lua, "native")
        let script = "coroutine.wrap(function() native.watch(function() callbackCount = (callbackCount or 0) + 1 end) end)(); collectgarbage('collect')"
        let result = script.withCString { luaL_loadstring(lua, $0) }
        precondition(result == LUA_OK && lua_pcallk(lua, 0, 0, 0, 0, nil) == LUA_OK)
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        lua_getglobal(lua, "callbackCount")
        precondition(lua_tointegerx(lua, -1, nil) >= 2, "Callback must survive coroutine collection")
        lua_close(lua)
        // Drain another timer interval and any background CLI completion. The
        // userdata finalizer must have invalidated the observer before close.
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        print("Marta runtime checks passed: hard timeout, coroutine GC, VM close with pending callbacks")
    }
}

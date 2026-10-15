#!/usr/bin/env python3
"""Exercise the real Sheru runner with a simulated host.exec bridge."""
import base64
import json
import os
import select
import subprocess
import tempfile
import uuid
from pathlib import Path


RUNNER = Path("/Applications/Sheru.app/Contents/Resources/sheru-extension-runner")
EXTENSION_DIR = Path(__file__).resolve().parent
MOUNT_ID = "70f4ca3c-9ec0-4fd1-9eb6-7c3c7cd40107"
RECEIPT_ID = "8a79d192-90f0-4ad1-a5ea-f08463b54445"
CLI_PATH = "/Applications/CloudMount.app/Contents/MacOS/cloudmountctl"
MOUNT_PATH = str(Path.home() / "CloudMount" / "Runner Fixture")
MANIFEST_PATH = EXTENSION_DIR / "manifest.json"


class Runner:
    def __init__(self, home):
        env = os.environ.copy()
        env["HOME"] = str(home)
        self.process = subprocess.Popen(
            [str(RUNNER), "--extension-dir", str(EXTENSION_DIR)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
            env=env,
        )
        self.request_id = 1

    def send(self, method, params):
        request_id = self.request_id
        self.request_id += 1
        frame = {"id": request_id, "method": method, "params": params}
        self.process.stdin.write(json.dumps(frame, separators=(",", ":")) + "\n")
        self.process.stdin.flush()
        return request_id

    def next_frame(self, timeout=5):
        ready, _, _ = select.select([self.process.stdout, self.process.stderr], [], [], timeout)
        if not ready:
            raise AssertionError("runner produced no frame within timeout")
        stream = ready[0]
        line = stream.readline()
        if stream is self.process.stderr:
            raise AssertionError(f"runner stderr: {line.rstrip()}")
        return json.loads(line)

    def reply_exec(self, frame, result):
        assert frame["method"] == "host.exec", frame
        params = frame["params"]
        assert params["bin"] == CLI_PATH, params
        assert params["args"] == [], params
        raw_request = base64.b64decode(params["stdinB64"]).decode("utf-8")
        request = json.loads(raw_request)
        assert raw_request.endswith("\n"), raw_request
        if callable(result):
            result = result(request)
        response = json.dumps({"ok": True, "result": result}, separators=(",", ":")).encode("utf-8")
        reply = {
            "id": frame["id"],
            "ok": True,
            "result": {
                "code": 0,
                "stdoutB64": base64.b64encode(response).decode("ascii"),
                "stderrB64": "",
            },
        }
        self.process.stdin.write(json.dumps(reply, separators=(",", ":")) + "\n")
        self.process.stdin.flush()
        return request

    def call(self, method, params, response_for_request):
        request_id = self.send(method, params)
        requests = []
        while True:
            frame = self.next_frame()
            if frame.get("method") == "host.exec":
                request = self.reply_exec(frame, response_for_request)
                requests.append(request)
                continue
            assert frame.get("id") == request_id, frame
            return frame, requests

    def stop(self):
        if self.process.poll() is None:
            self.process.stdin.close()
            try:
                self.process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                self.process.terminate()
                self.process.wait(timeout=3)


def mount_record(mount_path=MOUNT_PATH):
    return {
        "mountID": MOUNT_ID,
        "root": mount_path,
        "readOnly": False,
        "state": "mounted",
    }


def trash_result():
    return {
        "items": [{
            "id": RECEIPT_ID,
            "originalPath": "sample.txt",
            "trashedPath": ".cloudmount-trash/" + RECEIPT_ID,
            "deletedAt": "2026-10-14T12:00:00Z",
            "size": 18,
            "isDirectory": False,
        }]
    }


def simulated_cli_for(record):
    receipts = [trash_result()["items"][0]]
    def simulated_cli(req):
        if req == {"request": "list"}:
            return [record]
        if req.get("request") == "list":
            return {
                "mountID": MOUNT_ID,
                "root": record["root"],
                "path": req["path"],
                "items": [{"path": "sample.txt", "size": 18, "isDirectory": False, "state": "online"}],
            }
        if req.get("request") == "trash-list":
            return {"items": list(receipts)}
        if req.get("request") == "status":
            return {"mountID": MOUNT_ID, "root": record["root"], "online": True, "paused": False,
                    "initialized": True, "identityBlocked": False, "readOnly": False, "queued": 0,
                    "uploading": 0, "errors": 0, "conflicts": 0, "bytesUsed": 4096}
        if req.get("request") == "action" and req.get("action") == "trash":
            receipts.append({"id": req["operationID"], "originalPath": req["path"],
                             "trashedPath": ".cloudmount-trash/" + req["operationID"],
                             "deletedAt": "2026-10-14T12:00:00Z", "size": 18, "isDirectory": False})
        return {"accepted": True, **({"operationID": req["operationID"]} if req.get("operationID") else {})}
    return simulated_cli


def main():
    if not RUNNER.is_file():
        raise SystemExit(f"Sheru runner not found: {RUNNER}")
    manifest = json.loads(MANIFEST_PATH.read_text(encoding="utf-8"))
    assert manifest["class"] == "fs-provider", manifest
    assert manifest["runtime"] == {"type": "sheru-ts", "entry": "extension.js"}, manifest
    assert manifest["services"]["nodes"]["enumerate"] is False, "single fs-provider must not advertise per-mount nodes"
    assert manifest["services"]["fs"]["flavor"] == "faithful"
    assert manifest["execTools"] == [CLI_PATH], manifest.get("execTools")
    assert manifest["services"]["fs"]["canDelete"] is True
    assert manifest["services"]["fs"]["canUndo"] is False
    extension_source = (EXTENSION_DIR / "extension.js").read_text(encoding="utf-8")
    assert f'const CLI = "{CLI_PATH}";' in extension_source
    with tempfile.TemporaryDirectory(prefix="cloudmount-sheru-runner-") as home:
        mount_dir = Path(home) / "CloudMount" / "Runner Fixture"
        mount_dir.mkdir(parents=True)
        (mount_dir / "sample.txt").write_text("mounted file bytes\n", encoding="utf-8")
        record = mount_record(str(mount_dir))
        simulated_cli = simulated_cli_for(record)
        runner = Runner(home)
        try:
            describe_id = runner.send("node.describe", {"params": {}})
            describe = runner.next_frame()
            assert describe == {"id": describe_id, "ok": True, "result": {"id": "cloudmount", "protocol": 2}}, describe

            enumerated, enum_requests = runner.call("nodes.enumerate", {}, simulated_cli)
            assert enumerated.get("ok") is False and "does not serve nodes.enumerate" in str(enumerated.get("error")), enumerated
            assert enum_requests == [], "disabled enumeration must not ask the CLI to publish child nodes"

            empty, empty_requests = runner.call("fs.list", {"path": "", "showHidden": False}, [])
            assert empty.get("ok") is True and empty["result"] == {"entries": [], "nextCursor": None, "total": 0}, empty
            assert empty_requests == [{"request": "list"}], empty_requests

            other_ids = ["20f4ca3c-9ec0-4fd1-9eb6-7c3c7cd40107", "30f4ca3c-9ec0-4fd1-9eb6-7c3c7cd40107"]
            others = [{**record, "mountID": mount_id,
                       "root": str(Path(home) / "CloudMount" / f"Same name-{mount_id[:6]}"),
                       "readOnly": index == 0} for index, mount_id in enumerate(other_ids)]
            multiple, multiple_requests = runner.call("fs.list", {"path": "", "showHidden": False}, [record, *others])
            assert multiple.get("ok") is True and multiple["result"]["total"] == 3, multiple
            entries = multiple["result"]["entries"]
            assert {entry["path"] for entry in entries} == {f"{mount_id}/" for mount_id in [MOUNT_ID, *other_ids]}, entries
            assert all(entry["isDir"] for entry in entries), entries
            assert len({entry["name"] for entry in entries}) == 3, "same-named connections must remain distinguishable"
            assert all(mount_id in entries[index + 1]["name"] for index, mount_id in enumerate(other_ids)), entries
            assert "只读" in entries[1]["name"], entries
            assert multiple_requests == [{"request": "list"}], multiple_requests

            disappeared, disappeared_requests = runner.call("fs.list", {"path": f"{MOUNT_ID}/"}, others)
            assert disappeared.get("ok") is False and "not an active v2 mounted session" in str(disappeared.get("error")), disappeared
            assert disappeared_requests == [{"request": "list"}], disappeared_requests

            list_root, root_requests = runner.call("fs.list", {"path": "", "showHidden": False, "cursor": None, "limit": 20}, simulated_cli)
            assert root_requests == [{"request": "list"}], root_requests
            assert list_root.get("ok") is True, list_root
            root = list_root["result"]["entries"]
            assert list_root["ok"] is True and root[0]["path"] == f"{MOUNT_ID}/", list_root
            assert "已挂载" in root[0]["name"], root

            custom_root = str(Path(home) / "arbitrary" / "Custom Mount")
            custom_record = mount_record(custom_root)
            custom_listing, custom_requests = runner.call("fs.list", {"path": "", "showHidden": False}, [custom_record])
            assert custom_listing.get("ok") is True, custom_listing
            assert custom_listing["result"]["entries"][0]["path"] == f"{MOUNT_ID}/", custom_listing
            assert custom_requests == [{"request": "list"}], custom_requests

            malformed_roots = [
                "relative/mount",
                "/",
                custom_root + "/../escape",
                custom_root + "/line\nbreak",
                custom_root + "/carriage\rreturn",
                custom_root + "/nul\x00byte",
            ]
            for malformed_root in malformed_roots:
                invalid_record = mount_record(malformed_root)
                invalid_listing, invalid_requests = runner.call(
                    "fs.list", {"path": "", "showHidden": False}, [invalid_record]
                )
                assert invalid_listing.get("ok") is False and "invalid mounted root" in str(invalid_listing.get("error")), (malformed_root, invalid_listing)
                assert invalid_requests == [{"request": "list"}], (malformed_root, invalid_requests)

            nested_id = "40f4ca3c-9ec0-4fd1-9eb6-7c3c7cd40107"
            nested_records = [custom_record, mount_record(custom_root + "/child") | {"mountID": nested_id}]
            nested_listing, nested_requests = runner.call(
                "fs.list", {"path": "", "showHidden": False}, nested_records
            )
            assert nested_listing.get("ok") is False and "ambiguous mounted roots" in str(nested_listing.get("error")), nested_listing
            assert nested_requests == [{"request": "list"}], nested_requests

            root_commands, root_command_requests = runner.call("commands.list", {"path": ""}, None)
            assert root_commands.get("ok") is True and root_commands["result"] == {"commands": []}, root_commands
            assert root_command_requests == [], root_command_requests
            aggregate_delete, aggregate_delete_requests = runner.call("fs.delete", {"path": ""}, simulated_cli)
            assert aggregate_delete.get("ok") is False and aggregate_delete_requests == [], aggregate_delete
            for invalid_path in ("../sample.txt", f"{MOUNT_ID}/../sample.txt", f"/{MOUNT_ID}/sample.txt"):
                invalid, invalid_requests = runner.call("fs.read", {"path": invalid_path}, simulated_cli)
                assert invalid.get("ok") is False and invalid_requests == [], invalid

            read_only, read_only_requests = runner.call("fs.createFile", {"dir": f"{MOUNT_ID}/", "name": "forbidden.txt"}, [{**record, "readOnly": True}])
            assert read_only.get("ok") is False and "read-only" in str(read_only.get("error")), read_only
            assert read_only_requests == [{"request": "list"}] and not (mount_dir / "forbidden.txt").exists(), read_only_requests

            outside = Path(home) / "outside"
            outside.mkdir()
            (outside / "private.txt").write_text("outside mounted directory", encoding="utf-8")
            (mount_dir / "escape").symlink_to(outside, target_is_directory=True)
            escaped, escaped_requests = runner.call("fs.read", {"path": f"{MOUNT_ID}/escape/private.txt"}, simulated_cli)
            assert escaped.get("ok") is False and "symlink escapes" in str(escaped.get("error")), escaped
            assert escaped_requests == [{"request": "list"}], escaped_requests

            file_list, requests = runner.call("fs.list", {"path": f"{MOUNT_ID}/", "showHidden": False, "cursor": None, "limit": 20}, simulated_cli)
            assert requests == [{"request": "list"}, {"request": "list", "mountID": MOUNT_ID, "path": ""}, {"request": "trash-list", "mountID": MOUNT_ID}], requests
            assert file_list["ok"] is True and any(row["path"] == f"{MOUNT_ID}/sample.txt" for row in file_list["result"]["entries"]), file_list

            read, read_requests = runner.call("fs.read", {"path": f"{MOUNT_ID}/sample.txt", "maxBytes": 1024}, simulated_cli)
            assert read_requests == [{"request": "list"}], read_requests
            assert read["ok"] is True and read["result"] == {"encoding": "utf8", "data": "mounted file bytes\n", "truncated": False}, read

            create_reply, created = runner.call("fs.createFile", {"dir": f"{MOUNT_ID}/", "name": "created.txt"}, simulated_cli)
            assert created == [{"request": "list"}] and (mount_dir / "created.txt").is_file(), created

            commands, _ = runner.call("commands.list", {"path": f"{MOUNT_ID}/sample.txt"}, None)
            command_ids = {item["id"] for item in commands["result"]["commands"]}
            expected = {"cloudmount.pin", "cloudmount.unpin", "cloudmount.evict", "cloudmount.sync"}
            assert commands["ok"] is True and command_ids == expected, commands

            for action in sorted(expected):
                action_name = action.removeprefix("cloudmount.")
                result, cli_requests = runner.call("commands.invoke", {
                    "command": action,
                    "path": f"{MOUNT_ID}/folder/sample.txt",
                    "args": {},
                }, simulated_cli)
                assert cli_requests[0] == {"request": "list"}
                cli_request = cli_requests[1]
                assert cli_request["request"] == "action" and cli_request["mountID"] == MOUNT_ID
                assert cli_request["path"] == "folder/sample.txt" and cli_request["action"] == action_name, cli_request
                assert "operationID" not in cli_request, cli_request
                assert result["ok"] is True, result
                assert "token" not in json.dumps(cli_request, sort_keys=True).lower()

            trash_listing, trash_requests = runner.call("fs.list", {"path": f"{MOUNT_ID}/.cloudmount-trash/", "showHidden": True}, simulated_cli)
            assert trash_requests == [{"request": "list"}, {"request": "trash-list", "mountID": MOUNT_ID}], trash_requests
            assert trash_listing["ok"] is True and trash_listing["result"]["entries"][0]["path"] == f"{MOUNT_ID}/.cloudmount-trash/{RECEIPT_ID}", trash_listing

            restore, restore_requests = runner.call("commands.invoke", {
                "command": "cloudmount.restore", "path": f"{MOUNT_ID}/.cloudmount-trash/{RECEIPT_ID}", "args": {}
            }, simulated_cli)
            assert restore["ok"] is True
            assert restore_requests == [
                {"request": "list"},
                {"request": "trash-list", "mountID": MOUNT_ID},
                {"request": "restore", "mountID": MOUNT_ID, "operationID": RECEIPT_ID},
            ], restore_requests

            deleted, delete_requests = runner.call("fs.delete", {"path": f"{MOUNT_ID}/sample.txt"}, simulated_cli)
            assert deleted["ok"] is True and deleted["result"]["path"] == f"{MOUNT_ID}/", deleted
            delete_action = next(req for req in delete_requests if req.get("request") == "action")
            assert delete_action["action"] == "delete" and delete_action["path"] == "sample.txt", delete_action
            assert str(uuid.UUID(delete_action["operationID"])) == delete_action["operationID"], delete_action
            assert not any(req.get("action") == "trash" for req in delete_requests), delete_requests
            assert (mount_dir / "sample.txt").is_file(), "simulated host must not touch mounted fixture files"

            root_delete, root_delete_requests = runner.call("fs.delete", {"path": f"{MOUNT_ID}/"}, simulated_cli)
            assert root_delete.get("ok") is False and "root cannot be deleted" in str(root_delete.get("error")), root_delete
            assert root_delete_requests == [{"request": "list"}], root_delete_requests

            print("PASS: singleton fs-provider manifest; child enumeration is unsupported without CLI calls; aggregate fs.list covers zero, one, and three connections, distinct same-name paths, and removed mounts.")
            print("PASS: aggregate-root protection, read-only writes, traversal/symlink rejection, mounted-file read/create, historical trash projection/restore, permanent delete, and pin/unpin/evict/sync routing.")
            print("PASS: parseMounts accepts a custom absolute root outside ~/CloudMount and rejects malformed, traversing, and nested roots.")
        finally:
            runner.stop()

        child = Runner(home)
        try:
            frame_id = child.send("node.describe", {"params": {"deviceId": MOUNT_ID}})
            assert child.next_frame()["id"] == frame_id
            listing, _ = child.call("fs.list", {"path": "", "showHidden": False}, simulated_cli)
            assert any(item["path"] == "sample.txt" for item in listing["result"]["entries"]), listing
            read, _ = child.call("fs.read", {"path": "sample.txt", "maxBytes": 1024}, simulated_cli)
            assert read["result"]["data"] == "mounted file bytes\n", read
            deleted, requests = child.call("fs.delete", {"path": "sample.txt"}, simulated_cli)
            assert deleted["ok"] is True and deleted["result"]["path"] == "", deleted
            request = next(req for req in requests if req.get("request") == "action")
            assert request["path"] == "sample.txt" and request["action"] == "delete", request
            assert str(uuid.UUID(request["operationID"])) == request["operationID"], request
            invalid_root, invalid_requests = child.call("fs.delete", {"path": ""}, simulated_cli)
            assert invalid_root.get("ok") is False and "root cannot be deleted" in str(invalid_root.get("error")), invalid_root
            assert invalid_requests == [{"request": "list"}], invalid_requests
            print("PASS: legacy deviceId locations still use relative paths for listing/read/permanent deletion and reject deleting the mount root; no child nodes are advertised.")
        finally:
            child.stop()


if __name__ == "__main__":
    main()

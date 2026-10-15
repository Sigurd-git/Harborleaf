"""Isolated contract tests for offline fault acceptance entrypoints."""
from __future__ import annotations

import importlib.util
from pathlib import Path
import subprocess
import sys
import unittest

ROOT = Path(__file__).resolve().parents[2]


def load(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    assert spec and spec.loader
    spec.loader.exec_module(module)
    return module


faults = load("validate_offline_faults", ROOT / "scripts" / "validate-offline-faults.py")
namespace = load("validate_offline_namespace_faults",
                 ROOT / "scripts" / "validate-offline-namespace-faults.py")
response_loss_fixture = load("offline_response_loss_fixture",
                             ROOT / "Tests" / "OfflineFaultTooling" / "response_loss_fixture.py")


class DatabaseEvidenceTests(unittest.TestCase):
    def test_database_evidence_reads_committed_store_without_mutating_it(self):
        # The production-shaped schema is provisioned only inside a temporary directory.
        import sqlite3
        import tempfile

        with tempfile.TemporaryDirectory() as temporary:
            store = Path(temporary)
            (store / "content").mkdir()
            (store / "snapshots").mkdir()
            connection = sqlite3.connect(store / "state.sqlite")
            connection.executescript("""
                CREATE TABLE ops(id,node,kind,path,state,generation,size,hash,tries,bytes,error);
                CREATE TABLE nodes(id,parent,name,dir,size,generation,complete,deleted,conflict);
                CREATE TABLE meta(key,value);
                CREATE TABLE chunks(offset,length,data,node,seq);
                INSERT INTO ops VALUES('op',1,'upload','proof.bin','queued',1,3,'hash',0,0,'');
                INSERT INTO nodes VALUES(1,0,'proof.bin',0,3,1,1,0,0);
                INSERT INTO meta VALUES('volume','volume-id');
                INSERT INTO meta VALUES('identity','identity-hash');
                INSERT INTO chunks VALUES(0,3,X'616263',1,1);
            """)
            connection.commit()
            connection.close()
            before = (store / "state.sqlite").read_bytes()
            evidence = faults.database_evidence(store, "proof.bin")
            self.assertEqual(evidence["operations"][0]["id"], "op")
            self.assertEqual(evidence["local_sha256"], faults.digest(b"abc"))
            self.assertEqual(evidence["integrity_check"], "ok")
            self.assertEqual((store / "state.sqlite").read_bytes(), before)

    def test_permanent_delete_evidence_reads_uuid_receipt_and_linked_ops(self):
        import sqlite3
        import tempfile

        with tempfile.TemporaryDirectory() as temporary:
            store = Path(temporary)
            connection = sqlite3.connect(store / "state.sqlite")
            connection.executescript("""
                CREATE TABLE permanent_deletes(operation_id TEXT, path TEXT, is_directory INTEGER, accepted_at TEXT);
                CREATE TABLE permanent_delete_ops(operation_id TEXT, sync_id TEXT);
                CREATE TABLE ops(id TEXT, kind TEXT, path TEXT, state TEXT);
                INSERT INTO permanent_deletes VALUES('same-uuid','proof.bin',0,'2026-10-15T00:00:00Z');
                INSERT INTO permanent_delete_ops VALUES('same-uuid','delete-op');
                INSERT INTO ops VALUES('delete-op','delete','proof.bin','done');
            """)
            connection.commit()
            connection.close()
            before = (store / "state.sqlite").read_bytes()
            evidence = namespace.permanent_delete_evidence(store, "same-uuid")
            self.assertEqual(evidence["receipt"]["operation_id"], "same-uuid")
            self.assertEqual(evidence["linked_ops"][0]["state"], "done")
            self.assertEqual(evidence["integrity_check"], "ok")
            self.assertEqual((store / "state.sqlite").read_bytes(), before)


class ToolContractTests(unittest.TestCase):
    def test_response_loss_expected_state_uses_live_namespace_names(self):
        payload = b"bytes"
        expected = {"renamed.bin": {"bytes": len(payload),
                                     "sha256": namespace.digest(payload)}}
        self.assertEqual(namespace.response_loss_expected_remote(
            "rename", "old.bin", "renamed.bin", payload), expected)
        self.assertEqual(namespace.response_loss_expected_remote(
            "delete", "unrelated.bin", "deleted.bin", payload),
            {"unrelated.bin": {"bytes": len(payload), "sha256": namespace.digest(payload)}})
        self.assertEqual(namespace.response_loss_database_name(
            "rename", "old.bin", "renamed.bin"), "renamed.bin")
        self.assertEqual(namespace.response_loss_database_name(
            "delete", "unrelated.bin", "deleted.bin"), "unrelated.bin")

    def test_conflict_copy_response_loss_matches_only_deterministic_owned_path(self):
        root = ROOT / ".test-work" / "conflict-fault-path-test-root"
        original = "folder/report %.bin"
        conflict = "folder/report % (CloudMount 冲突 abcdef12-345).bin"
        self.assertEqual(response_loss_fixture.conflict_upload_relative_path(
            root, str(root / conflict), original, filesystem_path=True), conflict)
        self.assertEqual(response_loss_fixture.conflict_upload_relative_path(
            root, "/" + conflict, original), conflict)
        self.assertIsNone(response_loss_fixture.conflict_upload_relative_path(
            root, str(root / "elsewhere" / Path(conflict).name), original,
            filesystem_path=True))
        self.assertIsNone(response_loss_fixture.conflict_upload_relative_path(
            root, str(root / "folder" / "report (CloudMount 冲突 abcdef123456)%.bin"),
            original, filesystem_path=True))
        self.assertEqual(namespace.conflict_copy_name("folder/report %.bin",
                                                     "abcdef12-3456-7890"), conflict)
        # A literal URL escape, fragment marker or question mark is part of a
        # filesystem name. Decode URI paths once, never FTP/SFTP filesystem paths.
        from urllib.parse import quote
        special_original = "folder/report %20 #?.bin"
        special_conflict = namespace.conflict_copy_name(special_original, "abcdef12-3456-7890")
        self.assertEqual(response_loss_fixture.conflict_upload_relative_path(
            root, str(root / special_conflict), special_original, filesystem_path=True), special_conflict)
        self.assertEqual(response_loss_fixture.conflict_upload_relative_path(
            root, "/" + quote(special_conflict, safe="/"), special_original), special_conflict)

    def test_ftp_fault_path_matches_fixture_owned_target_basename_only(self):
        root = ROOT / ".test-work" / "ftp-fault-path-test-root"
        self.assertTrue(response_loss_fixture.ftp_fault_path_matches(
            root, str(root / "rename-proof.bin"), "rename-proof.bin"))
        self.assertTrue(response_loss_fixture.ftp_fault_path_matches(
            root, "./rename-proof.bin", "rename-proof.bin"))
        self.assertFalse(response_loss_fixture.ftp_fault_path_matches(
            root, "../outside/rename-proof.bin", "rename-proof.bin"))
        self.assertFalse(response_loss_fixture.ftp_fault_path_matches(
            root, "another.bin", "rename-proof.bin"))

    def test_namespace_scenarios_are_explicit_and_bounded(self):
        self.assertEqual(namespace.SCENARIOS, ("namespace", "space"))
        self.assertEqual(namespace._faults.KINDS, ("webdav", "ftp", "sftp"))
        self.assertEqual(namespace.RESPONSE_LOSS_OPERATIONS,
                         ("rename", "delete", "conflict-upload"))
        self.assertEqual(namespace.REMOTE_MUTATION_BOUNDARIES,
                         ("before-remote-mutation", "after-remote-mutation"))

    def test_harness_defaults_write_reports_only_under_test_work(self):
        self.assertTrue(faults.DEFAULT_OUTPUT.is_relative_to(ROOT / ".test-work"))
        self.assertTrue(namespace.WORK_ROOT.is_relative_to(ROOT / ".test-work"))

    def test_namespace_cli_requires_an_explicit_binary(self):
        completed = subprocess.run([sys.executable,
                                    str(ROOT / "scripts" / "validate-offline-namespace-faults.py")],
                                   capture_output=True, text=True, timeout=10)
        self.assertEqual(completed.returncode, 2)
        self.assertIn("--binary", completed.stderr)

    def test_upload_cli_rejects_report_output_outside_test_work(self):
        completed = subprocess.run([sys.executable,
                                    str(ROOT / "scripts" / "validate-offline-faults.py"),
                                    "--output", str(ROOT / "docs" / "must-not-write.json")],
                                   capture_output=True, text=True, timeout=10)
        self.assertNotEqual(completed.returncode, 0)
        self.assertIn("report output must stay under .test-work", completed.stderr)


if __name__ == "__main__":
    unittest.main()

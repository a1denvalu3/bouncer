import http.client
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch

from dashboard import app


ROOT = Path(__file__).resolve().parents[1]


class DashboardTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.db_path = self.dir / "bouncer.db"
        conn = sqlite3.connect(self.db_path)
        conn.executescript(
            """
            CREATE TABLE pr_reviews (repo TEXT, pr_number INTEGER, head_oid TEXT,
                updated_at DATETIME DEFAULT CURRENT_TIMESTAMP, PRIMARY KEY (repo, pr_number));
            CREATE TABLE pr_reports (id INTEGER PRIMARY KEY AUTOINCREMENT, repo TEXT,
                pr_number INTEGER, head_oid TEXT, report_text TEXT, metrics_json TEXT,
                created_at DATETIME DEFAULT CURRENT_TIMESTAMP);
            CREATE TABLE backfill_ledger (repo TEXT PRIMARY KEY, ledger_text TEXT,
                updated_at DATETIME DEFAULT CURRENT_TIMESTAMP);
            """
        )
        conn.execute(
            "INSERT INTO pr_reviews (repo, pr_number, head_oid) VALUES ('org/repo', 1, 'aaa')"
        )
        conn.execute(
            "INSERT INTO pr_reviews (repo, pr_number, head_oid) VALUES ('org/repo', 2, 'bbb')"
        )
        conn.execute(
            "INSERT INTO pr_reports (id, repo, pr_number, head_oid, report_text, metrics_json) "
            "VALUES (1, 'org/repo', 1, 'aaa', ?, ?)",
            ("---\ntitle: Vuln\nseverity: high\n---\nBody", '{"cost":"$0.50"}'),
        )
        # Row with NULL report_text (valid per db_helper.sh schema)
        conn.execute(
            "INSERT INTO pr_reports (id, repo, pr_number, head_oid, report_text, metrics_json) "
            "VALUES (2, 'org/repo', 2, 'bbb', NULL, NULL)"
        )
        # Row with empty-string report_text
        conn.execute(
            "INSERT INTO pr_reports (id, repo, pr_number, head_oid, report_text, metrics_json) "
            "VALUES (3, 'org/repo', 3, 'ccc', '', NULL)"
        )
        conn.commit()
        conn.close()
        with app._compat_lock:
            app._compat_cache.clear()

    def tearDown(self):
        self.tmp.cleanup()

    def make_fake_run(self, require_v3=False):
        calls = []

        def fake_run(cmd, input="", capture_output=True, text=True, timeout=30):
            calls.append({"cmd": cmd, "input": input})
            if require_v3 and "PRAGMA cipher_compatibility = 3;" not in input:
                return subprocess.CompletedProcess(
                    cmd, 1, stdout="ok\n", stderr="Parse error: file is not a database\n"
                )
            conn = sqlite3.connect(self.db_path)
            cur = conn.cursor()
            out_lines = ["ok"]
            buf = ""
            for line in input.splitlines(True):
                stripped = line.strip()
                if stripped.startswith(".") or stripped.upper().startswith("PRAGMA KEY"):
                    continue
                if stripped.upper().startswith("PRAGMA CIPHER_COMPATIBILITY"):
                    continue
                if stripped.upper().startswith("PRAGMA QUERY_ONLY"):
                    continue
                buf += line
                if sqlite3.complete_statement(buf):
                    stmt = buf.strip()
                    buf = ""
                    if not stmt:
                        continue
                    cur.execute(stmt)
                    for row in cur.fetchall():
                        out_lines.append("|".join("" if v is None else str(v) for v in row))
            conn.close()
            return subprocess.CompletedProcess(cmd, 0, stdout="\n".join(out_lines) + "\n", stderr="")

        return fake_run, calls

    def test_null_and_empty_reports_handled_and_single_sqlcipher_call_for_list(self):
        fake_run, calls = self.make_fake_run(require_v3=False)
        with patch.object(app, "DB_PATH", str(self.db_path)), \
                patch.object(app, "PASSPHRASE", "sec'ret"), \
                patch.object(app.subprocess, "run", side_effect=fake_run):
            reports, tracked = app.fetch_reports_and_review_count()
            self.assertEqual(len(calls), 1, "Expected 1 sqlcipher call for reports + review count")
            self.assertEqual(tracked, 2)
            self.assertEqual(len(reports), 3)
            by_id = {r["id"]: r for r in reports}
            self.assertEqual(by_id[2]["report_size"], 0)
            self.assertEqual(by_id[2]["report_head"], "")
            self.assertEqual(by_id[3]["report_size"], 0)

            # Passphrase must be streamed via stdin, never in argv
            self.assertNotIn("sec'ret", " ".join(calls[0]["cmd"]))
            self.assertIn("PRAGMA key = 'sec''ret';", calls[0]["input"])
            self.assertIn(".timeout ", calls[0]["input"])
            self.assertIn("PRAGMA query_only = ON;", calls[0]["input"])

            # Existing NULL/empty reports return "", missing report returns None
            self.assertEqual(app.fetch_report(2), "")
            self.assertEqual(app.fetch_report(3), "")
            self.assertIsNone(app.fetch_report(999))

    def test_sqlcipher_v3_compatibility_is_cached(self):
        fake_run, calls = self.make_fake_run(require_v3=True)
        with patch.object(app, "DB_PATH", str(self.db_path)), \
                patch.object(app, "PASSPHRASE", "secret"), \
                patch.object(app.subprocess, "run", side_effect=fake_run):
            # First query tries v4 (fails) then v3 (succeeds) -> 2 calls
            self.assertEqual(app.fetch_review_count(), 2)
            self.assertEqual(len(calls), 2)

            # Subsequent queries go straight to v3 -> 1 call each
            self.assertEqual(app.fetch_review_count(), 2)
            self.assertEqual(len(calls), 3)
            self.assertIn("PRAGMA cipher_compatibility = 3;", calls[2]["input"])

    def test_http_endpoints_and_missing_binary(self):
        fake_run, calls = self.make_fake_run(require_v3=False)
        with patch.object(app, "DB_PATH", str(self.db_path)), \
                patch.object(app, "PASSPHRASE", "secret"), \
                patch.object(app, "TOKEN", "tok123"), \
                patch.object(app.subprocess, "run", side_effect=fake_run):
            server = app.ThreadingHTTPServer(("127.0.0.1", 0), app.DashboardHandler)
            port = server.server_address[1]
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
                conn.request("GET", "/api/reports")
                self.assertEqual(conn.getresponse().status, 401)

                headers = {"Authorization": "Bearer tok123"}
                conn.request("GET", "/api/reports", headers=headers)
                resp = conn.getresponse()
                self.assertEqual(resp.status, 200)
                payload = json.loads(resp.read())
                self.assertEqual(payload["reviews_tracked"], 2)
                self.assertEqual(len(payload["reports"]), 3)
                self.assertEqual(len(calls), 1)

                conn.request("GET", "/api/reports/2", headers=headers)
                resp = conn.getresponse()
                self.assertEqual(resp.status, 200)
                self.assertEqual(json.loads(resp.read()), {"id": 2, "report_text": ""})

                conn.request("GET", "/api/reports/999", headers=headers)
                self.assertEqual(conn.getresponse().status, 404)
                conn.close()
            finally:
                server.shutdown()
                server.server_close()

        with patch.object(app, "DB_PATH", str(self.db_path)), \
                patch.object(app, "PASSPHRASE", "secret"), \
                patch.object(app.subprocess, "run", side_effect=FileNotFoundError("sqlcipher")):
            with self.assertRaisesRegex(app.DatabaseError, "not installed"):
                app.fetch_review_count()


if __name__ == "__main__":
    unittest.main()

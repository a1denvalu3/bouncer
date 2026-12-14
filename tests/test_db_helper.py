import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]

# Minimal sqlite3-backed sqlcipher shim that mimics SQLCipher 4.x CLI behavior:
# - enforces stdin-only PRAGMA key (never accepts key on argv if caller asserts)
# - logs every invocation (argv, timeout, key) so tests can verify security & batching
# - prints "ok" for PRAGMA key = '...';
# - supports .timeout <ms>, -bail, -batch, and simulated lock failures
FAKE_SQLCIPHER = f"""#!{sys.executable}
import json, os, re, sqlite3, sys

args = sys.argv[1:]
bail = "-bail" in args
db_path = [a for a in args if not a.startswith("-")][-1]
stdin_text = sys.stdin.read()

log_path = os.environ.get("FAKE_SQLCIPHER_LOG")
if log_path:
    with open(log_path, "a") as fh:
        fh.write(json.dumps({{"argv": args, "stdin_len": len(stdin_text)}}) + "\\n")

if os.environ.get("FAKE_SQLCIPHER_FAIL") == "1":
    sys.stderr.write("Error: database is locked\\n")
    sys.exit(1)

expected_key = os.environ.get("FAKE_SQLCIPHER_KEY")
conn = sqlite3.connect(db_path)
sql_lines = []
for raw_line in stdin_text.splitlines():
    line = raw_line.strip()
    if line.startswith(".timeout"):
        continue
    m = re.match(r"^PRAGMA\\s+key\\s*=\\s*'((?:[^']|'')*)';$", line, re.I)
    if m:
        supplied = m.group(1).replace("''", "'")
        print("ok")
        if expected_key is not None and supplied != expected_key:
            sys.stderr.write("Error: file is not a database\\n")
            if bail:
                sys.exit(1)
        continue
    sql_lines.append(raw_line)

script = "\\n".join(sql_lines)
cur = conn.cursor()
buf = ""
for line in script.splitlines(True):
    buf += line
    if sqlite3.complete_statement(buf):
        stmt = buf.strip()
        buf = ""
        if not stmt:
            continue
        try:
            cur.execute(stmt)
            rows = cur.fetchall()
            for row in rows:
                print("|".join("" if v is None else str(v) for v in row))
        except sqlite3.Error as exc:
            sys.stderr.write(f"Error: {{exc}}\\n")
            if bail:
                sys.exit(1)
conn.commit()
conn.close()
"""


class DbHelperTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.bin_dir = self.dir / "bin"
        self.bin_dir.mkdir()
        shim = self.bin_dir / "sqlcipher"
        shim.write_text(FAKE_SQLCIPHER)
        shim.chmod(0o755)
        self.db_path = self.dir / "bouncer.db"
        self.log_path = self.dir / "calls.jsonl"
        self.passphrase = "p@ss'with'quotes"

    def tearDown(self):
        self.tmp.cleanup()

    def env(self, **extra):
        env = {
            "PATH": f"{self.bin_dir}:{os.defpath}",
            "DB_PATH": str(self.db_path),
            "DB_PASSPHRASE": self.passphrase,
            "FAKE_SQLCIPHER_KEY": self.passphrase,
            "FAKE_SQLCIPHER_LOG": str(self.log_path),
        }
        env.update(extra)
        return env

    def run_bash(self, script, **extra_env):
        return subprocess.run(
            ["bash", "-c", script],
            env=self.env(**extra_env),
            capture_output=True,
            text=True,
            timeout=15,
        )

    def run_migrate(self, **extra_env):
        return subprocess.run(
            ["bash", str(ROOT / "scripts/migrate_db.sh")],
            env=self.env(**extra_env),
            capture_output=True,
            text=True,
            timeout=15,
        )

    def calls(self):
        if not self.log_path.exists():
            return []
        return [json.loads(line) for line in self.log_path.read_text().splitlines()]

    def test_passphrase_never_on_argv_and_handles_quotes(self):
        res = self.run_migrate()
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        calls = self.calls()
        self.assertGreater(len(calls), 0)
        for call in calls:
            self.assertIn("-bail", call["argv"])
            self.assertIn("-batch", call["argv"])
            for arg in call["argv"]:
                self.assertNotIn(self.passphrase, arg)
                self.assertNotIn("PRAGMA key", arg)

    def test_large_report_exceeding_arg_max_inserts_cleanly(self):
        self.assertEqual(self.run_migrate().returncode, 0)
        # 200 KiB report -> 400 KiB hex (> Linux 128 KiB MAX_ARG_STRLEN)
        payload = ("# Vulnerability PoC\n" + ("A" * 100) + "\n") * 1800
        self.assertGreater(len(payload), 200_000)
        report_file = self.dir / "big_report.md"
        metrics_file = self.dir / "metrics.json"
        report_file.write_text(payload)
        metrics_file.write_text('{"cost":"$1.23"}')

        res = self.run_bash(
            f'source "{ROOT}/scripts/db_helper.sh"\n'
            f'execute_sql_insert_file "org/repo" 42 "deadbeef" "{report_file}" "{metrics_file}"\n'
        )
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

        conn = sqlite3.connect(self.db_path)
        row = conn.execute(
            "SELECT repo, pr_number, head_oid, report_text, metrics_json FROM pr_reports"
        ).fetchone()
        conn.close()
        self.assertEqual(row[0], "org/repo")
        self.assertEqual(row[1], 42)
        self.assertEqual(row[2], "deadbeef")
        self.assertEqual(row[3], payload)
        self.assertEqual(row[4], '{"cost":"$1.23"}')

    def test_execute_sql_propagates_sqlcipher_failure(self):
        self.assertEqual(self.run_migrate().returncode, 0)
        res = self.run_bash(
            f'source "{ROOT}/scripts/db_helper.sh"\n'
            'execute_sql "SELECT 1;"\n',
            FAKE_SQLCIPHER_FAIL="1",
        )
        self.assertNotEqual(res.returncode, 0)

    def test_migrate_batches_state_json_in_single_invocation(self):
        state = {f"org/repo_name_{i}": f"oid{i:04d}" for i in range(50)}
        state_file = self.dir / "state.json"
        state_file.write_text(json.dumps(state))

        res = self.run_migrate(STATE_JSON_PATH=str(state_file))
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertFalse(state_file.exists())
        self.assertTrue((self.dir / "state.json.bak").exists())

        # Base schema + version query + 3 migrations = 5 calls (NOT 50+ calls)
        self.assertLessEqual(len(self.calls()), 6)

        conn = sqlite3.connect(self.db_path)
        count = conn.execute("SELECT count(*) FROM pr_reviews").fetchone()[0]
        sample = conn.execute(
            "SELECT head_oid FROM pr_reviews WHERE repo = ? AND pr_number = ?",
            ("org/repo_name", 42),
        ).fetchone()
        max_ver = conn.execute("SELECT MAX(version) FROM schema_migrations").fetchone()[0]
        conn.close()
        self.assertEqual(count, 50)
        self.assertEqual(sample, ("oid0042",))
        self.assertEqual(max_ver, 3)

    def test_migrate_skips_redundant_version_queries_when_up_to_date(self):
        self.assertEqual(self.run_migrate().returncode, 0)
        self.log_path.unlink()
        res = self.run_migrate()
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        # verify_db_passphrase + CREATE TABLE + single SELECT version = 3 calls
        self.assertEqual(len(self.calls()), 3)

    def test_report_has_finding_only_checks_leading_frontmatter(self):
        clean = self.dir / "clean.md"
        clean.write_text("---\ntitle: Clean\nfinding: false\n---\nBody\n")
        finding = self.dir / "finding.md"
        finding.write_text("---\ntitle: Bug\nfinding: true\n---\n---\nfinding: false\n---\n")
        no_fm = self.dir / "no_fm.md"
        no_fm.write_text("# Report\n\n---\nfinding: false\n---\n")

        for path, expected_rc in ((clean, 1), (finding, 0), (no_fm, 0)):
            with self.subTest(path=path.name):
                res = self.run_bash(
                    f'source "{ROOT}/scripts/db_helper.sh"\n'
                    f'report_has_finding "{path}"\n'
                )
                self.assertEqual(res.returncode, expected_rc, res.stdout + res.stderr)

    def test_mark_report_resolved_and_ledger_roundtrip(self):
        self.assertEqual(self.run_migrate().returncode, 0)
        report_file = self.dir / "r.md"
        report_file.write_text("---\nfinding: true\n---\nSQLi\n")
        ledger_file = self.dir / "ledger.md"
        ledger_file.write_text("## [PR #1] Bug with 'quotes'\n- severity: high\n")

        res = self.run_bash(
            f'source "{ROOT}/scripts/db_helper.sh"\n'
            f'execute_sql_insert_file "org/repo" 1 "abc" "{report_file}" ""\n'
            f'mark_report_resolved "org/repo" 1 5 "Fixed in PR #5\'s patch"\n'
            f'put_ledger "org/repo" "{ledger_file}"\n'
            f'get_ledger "org/repo"\n'
        )
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("Bug with 'quotes'", res.stdout)

        conn = sqlite3.connect(self.db_path)
        resolved = conn.execute(
            "SELECT resolved_by_pr, resolved_reason FROM pr_reports WHERE pr_number = 1"
        ).fetchone()
        conn.close()
        self.assertEqual(resolved, (5, "Fixed in PR #5's patch"))


if __name__ == "__main__":
    unittest.main()

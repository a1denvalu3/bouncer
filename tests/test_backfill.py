import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]

FAKE_SQLCIPHER = f"""#!{sys.executable}
import os, sqlite3, sys

args = sys.argv[1:]
db_path = os.environ["TEST_REAL_DB"]
pos = []
i = 0
while i < len(args):
    if args[i] == "-cmd":
        i += 2
        continue
    if args[i].startswith("-"):
        i += 1
        continue
    pos.append(args[i])
    i += 1

if len(pos) >= 2:
    raw_sql = pos[1]
else:
    raw_sql = sys.stdin.read()

sql_lines = []
for line in raw_sql.splitlines():
    s = line.strip()
    if s.startswith(".") or s.upper().startswith("PRAGMA KEY"):
        continue
    sql_lines.append(line)
query = "\\n".join(sql_lines).strip()

log_path = os.environ.get("TEST_SQL_LOG")
if log_path and query:
    with open(log_path, "a") as fh:
        fh.write(query + "\\n")

print("ok")
conn = sqlite3.connect(db_path, timeout=30)
cur = conn.cursor()
buf = ""
for line in (query + "\\n").splitlines(True):
    buf += line
    if sqlite3.complete_statement(buf):
        stmt = buf.strip()
        buf = ""
        if not stmt:
            continue
        cur.execute(stmt)
        for row in cur.fetchall():
            print("|".join("" if v is None else str(v) for v in row))
conn.commit()
conn.close()
"""

FAKE_GH = f"""#!{sys.executable}
import json, os, subprocess, sys

args = sys.argv[1:]
if args[:2] == ["auth", "setup-git"]:
    sys.exit(0)
if args[:2] == ["repo", "clone"]:
    subprocess.check_call(
        ["git", "clone", "--quiet", os.environ["TEST_REMOTE_GIT"], args[3]],
        stderr=subprocess.DEVNULL,
    )
    sys.exit(0)
if args[:2] == ["repo", "view"]:
    print("2024-01-01T00:00:00Z")
    sys.exit(0)
if args[:2] == ["pr", "view"]:
    pr_num = args[2]
    merged_map = json.loads(os.environ.get("TEST_MERGED_AT_MAP", "{{}}"))
    val = merged_map.get(pr_num)
    if val is None:
        sys.exit(1)
    print(val)
    sys.exit(0)
if args[:2] == ["pr", "list"]:
    if os.environ.get("TEST_FAIL_PR_LIST") == "1":
        sys.stderr.write("HTTP 403: API rate limit exceeded\\n")
        sys.exit(1)
    print(os.environ.get("TEST_PR_LIST_JSON", "[]"))
    sys.exit(0)
if args[:2] == ["pr", "diff"]:
    print("diff --git a/file.txt b/file.txt\\n+change\\n")
    sys.exit(0)
if args[:1] == ["api"]:
    pr_num = args[1].rsplit("/", 1)[-1]
    mapping = json.loads(os.environ.get("TEST_AUTHOR_MAP", "{{}}"))
    val = mapping.get(pr_num, "")
    if val:
        print(val)
    sys.exit(0)
sys.exit(0)
"""

FAKE_TIMEOUT = f"""#!{sys.executable}
import os, sys
os.execvp(sys.argv[4], sys.argv[4:])
"""

FAKE_NSPAWN = f"""#!{sys.executable}
import os, pathlib, sys

env_map = {{}}
args = sys.argv[1:]
i = 0
while i < len(args):
    if args[i] == "-E" and i + 1 < len(args):
        k, _, v = args[i + 1].partition("=")
        env_map[k] = v
        i += 2
        continue
    i += 1

metrics = env_map.get("PR_METRICS")
report = env_map.get("PR_REPORT")
resolutions = env_map.get("PR_RESOLUTIONS")
if metrics:
    pathlib.Path(metrics).write_text('{{"cost":"$0.02"}}')
if os.environ.get("TEST_WRITE_RESOLUTION") and resolutions:
    # Intentionally write WITHOUT a trailing newline to test EOF read handling
    pathlib.Path(resolutions).write_bytes(os.environ["TEST_WRITE_RESOLUTION"].encode())
if os.environ.get("TEST_WRITE_REPORT", "0") == "1" and report:
    pathlib.Path(report).write_text("---\\ntitle: Finding\\nfinding: true\\n---\\nBody\\n")
"""


def init_merged_fixture_repo(base_dir: Path):
    """Create a bare repo whose main branch already contains commits for PRs 1..4."""
    remote = base_dir / "origin.git"
    work = base_dir / "seed"
    subprocess.check_call(["git", "init", "--bare", "--quiet", str(remote)])
    subprocess.check_call(
        ["git", "clone", "--quiet", str(remote), str(work)],
        stderr=subprocess.DEVNULL,
    )
    for k, v in (("user.email", "test@example.com"), ("user.name", "Test")):
        subprocess.check_call(["git", "-C", str(work), "config", k, v])

    pr_oids = {}
    for pr in (1, 2, 3, 4):
        (work / "file.txt").write_text(f"pr-{pr}\n")
        subprocess.check_call(["git", "-C", str(work), "add", "file.txt"])
        subprocess.check_call(["git", "-C", str(work), "commit", "--quiet", "-m", f"PR {pr}"])
        oid = subprocess.check_output(["git", "-C", str(work), "rev-parse", "HEAD"], text=True).strip()
        pr_oids[pr] = oid
    subprocess.check_call(["git", "-C", str(work), "push", "--quiet", "origin", "HEAD:refs/heads/main"])
    subprocess.check_call(["git", "-C", str(remote), "symbolic-ref", "HEAD", "refs/heads/main"])
    return remote, pr_oids


class BackfillTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.app_dir = self.dir / "app"
        self.out_dir = self.dir / "out"
        self.tmp_dir = self.dir / "tmp"
        self.bin_dir = self.dir / "bin"
        for d in (self.app_dir, self.out_dir, self.tmp_dir, self.bin_dir):
            d.mkdir()
        (self.app_dir / "templates").symlink_to(ROOT / "templates")

        for name, content in (
            ("sqlcipher", FAKE_SQLCIPHER),
            ("gh", FAKE_GH),
            ("timeout", FAKE_TIMEOUT),
            ("systemd-nspawn", FAKE_NSPAWN),
        ):
            p = self.bin_dir / name
            p.write_text(content)
            p.chmod(0o755)

        self.db_path = self.out_dir / "bouncer.db"
        conn = sqlite3.connect(self.db_path)
        conn.executescript(
            """
            CREATE TABLE pr_reviews (repo TEXT, pr_number INTEGER, head_oid TEXT,
                updated_at DATETIME DEFAULT CURRENT_TIMESTAMP, PRIMARY KEY (repo, pr_number));
            CREATE TABLE pr_reports (id INTEGER PRIMARY KEY AUTOINCREMENT, repo TEXT,
                pr_number INTEGER, head_oid TEXT, report_text TEXT, metrics_json TEXT,
                created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
                resolved_by_pr INTEGER, resolved_reason TEXT, resolved_at DATETIME);
            CREATE TABLE backfill_ledger (repo TEXT PRIMARY KEY, ledger_text TEXT,
                updated_at DATETIME DEFAULT CURRENT_TIMESTAMP);
            """
        )
        conn.commit()
        conn.close()

        self.remote_git, self.pr_oids = init_merged_fixture_repo(self.dir)
        self.sql_log = self.dir / "sql.log"

    def tearDown(self):
        self.tmp.cleanup()

    def env(self, **extra):
        e = {
            "PATH": f"{self.bin_dir}:{os.defpath}",
            "APP_DIR": str(self.app_dir),
            "OUT_DIR": str(self.out_dir),
            "TMP_DIR": str(self.tmp_dir),
            "TEST_REAL_DB": str(self.db_path),
            "TEST_REMOTE_GIT": str(self.remote_git),
            "TEST_SQL_LOG": str(self.sql_log),
            "GITHUB_TOKEN": "ghp_test",
            "OPENROUTER_API_KEY": "sk-or-test",
            "DB_PASSPHRASE": "secret_passphrase",
            "TEST_WRITE_REPORT": "0",
        }
        e.update(extra)
        return e

    def test_invalid_bounds_and_inverted_range_abort(self):
        res_bad_date = subprocess.run(
            ["bash", str(ROOT / "scripts/backfill.sh"), "org/repo", "not-a-date"],
            env=self.env(), capture_output=True, text=True, timeout=10,
        )
        self.assertNotEqual(res_bad_date.returncode, 0)

        res_bad_end = subprocess.run(
            ["bash", str(ROOT / "scripts/backfill.sh"), "org/repo", "2024-01-01", "999"],
            env=self.env(TEST_MERGED_AT_MAP="{}"), capture_output=True, text=True, timeout=10,
        )
        self.assertNotEqual(res_bad_end.returncode, 0)

        res_inverted = subprocess.run(
            ["bash", str(ROOT / "scripts/backfill.sh"), "org/repo", "2024-06-01", "2024-01-01"],
            env=self.env(), capture_output=True, text=True, timeout=10,
        )
        self.assertNotEqual(res_inverted.returncode, 0)

    def test_pr_list_api_failure_aborts_instead_of_silent_empty(self):
        res = subprocess.run(
            ["bash", str(ROOT / "scripts/backfill.sh"), "org/repo", "2024-01-01", "2024-01-02"],
            env=self.env(TEST_FAIL_PR_LIST="1"), capture_output=True, text=True, timeout=10,
        )
        self.assertNotEqual(res.returncode, 0)

    def test_exact_timestamp_pr_bounds_bulk_resume_and_resolution_without_trailing_newline(self):
        # All 4 PRs merged on the SAME day (2024-05-10) at different hours.
        # Backfilling PR #2..#3 must exclude PR #1 (08:00) and PR #4 (20:00).
        prs = [
            {"number": 1, "mergedAt": "2024-05-10T08:00:00Z", "headRefOid": self.pr_oids[1], "headRefName": "p1", "baseRefName": "main"},
            {"number": 2, "mergedAt": "2024-05-10T10:00:00Z", "headRefOid": self.pr_oids[2], "headRefName": "p2", "baseRefName": "main"},
            {"number": 3, "mergedAt": "2024-05-10T14:00:00Z", "headRefOid": self.pr_oids[3], "headRefName": "p3", "baseRefName": "main"},
            {"number": 4, "mergedAt": "2024-05-10T20:00:00Z", "headRefOid": self.pr_oids[4], "headRefName": "p4", "baseRefName": "main"},
        ]
        merged_map = {str(p["number"]): p["mergedAt"] for p in prs}

        # Seed PR #2 as already reviewed AND having an open finding from PR #1
        conn = sqlite3.connect(self.db_path)
        conn.execute(
            "INSERT INTO pr_reviews(repo, pr_number, head_oid) VALUES (?, ?, ?)",
            ("org/repo", 2, self.pr_oids[2]),
        )
        conn.execute(
            "INSERT INTO pr_reports(repo, pr_number, head_oid, report_text) VALUES (?, ?, ?, ?)",
            ("org/repo", 1, self.pr_oids[1], "---\nfinding: true\n---\nOld bug\n"),
        )
        conn.commit()
        conn.close()

        res = subprocess.run(
            ["bash", str(ROOT / "scripts/backfill.sh"), "org/repo", "2", "3"],
            env=self.env(
                TEST_PR_LIST_JSON=json.dumps(prs),
                TEST_MERGED_AT_MAP=json.dumps(merged_map),
                # Single resolution line with leading '#' and NO trailing newline
                TEST_WRITE_RESOLUTION="#1|Fixed by PR #3 patch",
            ),
            capture_output=True, text=True, timeout=15,
        )
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

        conn = sqlite3.connect(self.db_path)
        reviewed = {r[0] for r in conn.execute("SELECT pr_number FROM pr_reviews").fetchall()}
        resolved = conn.execute(
            "SELECT resolved_by_pr, resolved_reason FROM pr_reports WHERE pr_number = 1"
        ).fetchone()
        conn.close()

        # PR #1 and #4 must NOT be reviewed; PR #2 was skipped via bulk lookup; PR #3 was reviewed
        self.assertEqual(reviewed, {2, 3})
        self.assertEqual(resolved, (3, "Fixed by PR #3 patch"))
        # Clean PR must not leak metrics or resolutions files in TMP_DIR
        self.assertEqual(list(self.tmp_dir.glob("metrics_*")), [])
        self.assertEqual(list(self.tmp_dir.glob("resolutions_*")), [])
        # Bulk resume: PR #2 must never have triggered an individual SELECT query
        sql_queries = self.sql_log.read_text().splitlines()
        self.assertFalse(any("pr_number=2" in q and q.startswith("SELECT") for q in sql_queries))

    def test_discovery_templates_align_with_runner_nonempty_report_requirement(self):
        for rel in (
            "templates/backfill/discovery_template.txt",
            "templates/discovery/discovery_template.txt",
        ):
            text = (ROOT / rel).read_text()
            self.assertNotIn("do NOT create the file at all", text)
            self.assertIn("finding: false", text)


if __name__ == "__main__":
    unittest.main()

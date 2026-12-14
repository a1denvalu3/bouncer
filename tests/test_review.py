import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import time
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
log_path = os.environ.get("TEST_GH_LOG")
if log_path:
    with open(log_path, "a") as fh:
        fh.write(json.dumps(args) + "\\n")

if args[:2] == ["auth", "setup-git"]:
    sys.exit(0)
if args[:2] == ["repo", "clone"]:
    # Clone the local fixture bare remote instead of GitHub
    subprocess.check_call(["git", "clone", "--quiet", os.environ["TEST_REMOTE_GIT"], args[3]])
    sys.exit(0)
if args[:2] == ["pr", "list"]:
    print(os.environ["TEST_PR_LIST_JSON"])
    sys.exit(0)
if args[:2] == ["pr", "view"]:
    print(os.environ["TEST_PR_VIEW_JSON"])
    sys.exit(0)
if args[:2] == ["pr", "diff"]:
    print("diff --git a/file.txt b/file.txt\\n+hello\\n")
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

# Fake timeout that simply strips its own flags and executes the inner command
FAKE_TIMEOUT = f"""#!{sys.executable}
import os, sys
# timeout -k 5m <duration> <cmd...>
cmd = sys.argv[4:]
os.execvp(cmd[0], cmd)
"""

# Fake systemd-nspawn that records active concurrency, verifies workspace state,
# and optionally writes/omits PR_REPORT and PR_METRICS.
FAKE_NSPAWN = f"""#!{sys.executable}
import fcntl, json, os, pathlib, sys, time

env_map = {{}}
workspace = None
args = sys.argv[1:]
i = 0
while i < len(args):
    a = args[i]
    if a == "-E" and i + 1 < len(args):
        k, _, v = args[i + 1].partition("=")
        env_map[k] = v
        i += 2
        continue
    if a.startswith("--bind=") and "target-repo-" in a:
        workspace = a.split("=", 1)[1]
    i += 1

counter_file = pathlib.Path(os.environ["TEST_CONCURRENCY_FILE"])
events_file = pathlib.Path(os.environ["TEST_EVENTS_FILE"])
lock_file = pathlib.Path(os.environ["TEST_CONCURRENCY_LOCK"])

def bump(delta):
    with open(lock_file, "w") as lf:
        fcntl.flock(lf, fcntl.LOCK_EX)
        cur = int(counter_file.read_text()) if counter_file.exists() else 0
        nxt = cur + delta
        counter_file.write_text(str(nxt))
        with open(events_file, "a") as ef:
            ef.write(json.dumps({{
                "workspace": workspace,
                "active": nxt,
                "ts": time.time(),
                "dirty_exists": (pathlib.Path(workspace) / "STALE_DIRTY_FILE").exists() if workspace else None,
                "nested_exists": len(list(pathlib.Path(workspace).glob("target-repo-*"))) > 0 if workspace else None,
                "head": os.popen(f"git -C '{{workspace}}' rev-parse HEAD").read().strip() if workspace else None,
                "origin_url": os.popen(f"git -C '{{workspace}}' remote get-url origin").read().strip() if workspace else None,
                "prompt_has_secret": os.environ.get("DB_PASSPHRASE", "") in (pathlib.Path(workspace) / ".opencode_discovery_prompt").read_text() if workspace else None,
            }}) + "\\n")

bump(1)
try:
    time.sleep(float(os.environ.get("TEST_WORKER_SLEEP", "0.25")))
    metrics_path = env_map.get("PR_METRICS")
    report_path = env_map.get("PR_REPORT")
    if metrics_path:
        pathlib.Path(metrics_path).write_text('{{"cost":"$0.05"}}')
    if os.environ.get("TEST_WRITE_REPORT", "1") == "1" and report_path:
        pathlib.Path(report_path).write_text("---\\ntitle: Test\\nfinding: true\\n---\\nBody\\n")
finally:
    bump(-1)
"""


def init_fixture_repo(base_dir: Path):
    """Create a bare origin repo with a base commit and PR commits on refs/pull/<n>/head."""
    remote = base_dir / "origin.git"
    work = base_dir / "seed"
    subprocess.check_call(["git", "init", "--bare", "--quiet", str(remote)])
    subprocess.check_call(
        ["git", "clone", "--quiet", str(remote), str(work)],
        stderr=subprocess.DEVNULL,
    )
    for k, v in (("user.email", "test@example.com"), ("user.name", "Test")):
        subprocess.check_call(["git", "-C", str(work), "config", k, v])
    (work / "file.txt").write_text("base\n")
    subprocess.check_call(["git", "-C", str(work), "add", "file.txt"])
    subprocess.check_call(["git", "-C", str(work), "commit", "--quiet", "-m", "base"])
    subprocess.check_call(["git", "-C", str(work), "push", "--quiet", "origin", "HEAD:refs/heads/main"])
    subprocess.check_call(["git", "-C", str(remote), "symbolic-ref", "HEAD", "refs/heads/main"])

    pr_oids = {}
    for pr in (1, 2, 3, 4, 5, 6):
        subprocess.check_call(["git", "-C", str(work), "checkout", "--quiet", "main"])
        subprocess.check_call(["git", "-C", str(work), "checkout", "--quiet", "-b", f"pr-{pr}"])
        (work / "file.txt").write_text(f"pr-{pr}\n")
        subprocess.check_call(["git", "-C", str(work), "commit", "--quiet", "-am", f"PR {pr}"])
        oid = subprocess.check_output(["git", "-C", str(work), "rev-parse", "HEAD"], text=True).strip()
        subprocess.check_call(["git", "-C", str(work), "push", "--quiet", "origin", f"HEAD:refs/pull/{pr}/head"])
        pr_oids[pr] = oid
    return remote, pr_oids


class ReviewScriptsTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.app_dir = self.dir / "app"
        self.out_dir = self.dir / "out"
        self.tmp_dir = self.dir / "tmp"
        self.bin_dir = self.dir / "bin"
        for d in (self.app_dir, self.out_dir, self.tmp_dir, self.bin_dir):
            d.mkdir()

        # Symlink templates into APP_DIR so scripts find them cleanly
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
                created_at DATETIME DEFAULT CURRENT_TIMESTAMP);
            """
        )
        conn.commit()
        conn.close()

        self.remote_git, self.pr_oids = init_fixture_repo(self.dir)
        self.sql_log = self.dir / "sql.log"
        self.gh_log = self.dir / "gh.log"
        self.conc_file = self.dir / "active.txt"
        self.events_file = self.dir / "events.jsonl"
        self.conc_lock = self.dir / "conc.lock"

    def tearDown(self):
        self.tmp.cleanup()

    def base_env(self, **extra):
        env = {
            "PATH": f"{self.bin_dir}:{os.defpath}",
            "APP_DIR": str(self.app_dir),
            "OUT_DIR": str(self.out_dir),
            "TMP_DIR": str(self.tmp_dir),
            "TEST_REAL_DB": str(self.db_path),
            "TEST_REMOTE_GIT": str(self.remote_git),
            "TEST_SQL_LOG": str(self.sql_log),
            "TEST_GH_LOG": str(self.gh_log),
            "TEST_CONCURRENCY_FILE": str(self.conc_file),
            "TEST_EVENTS_FILE": str(self.events_file),
            "TEST_CONCURRENCY_LOCK": str(self.conc_lock),
            "GITHUB_TOKEN": "ghp_test_token",
            "OPENROUTER_API_KEY": "sk-or-test",
            "DB_PASSPHRASE": "super_secret_db_key_xyz",
            "REPOS": "org/repo",
            "WORKER_POLL_INTERVAL": "0.05",
            "TEST_WORKER_SLEEP": "0.25",
            "TEST_WRITE_REPORT": "1",
        }
        env.update(extra)
        return env

    def wait_for_reviews(self, expected_count, timeout=10.0):
        deadline = time.time() + timeout
        while time.time() < deadline:
            conn = sqlite3.connect(self.db_path)
            cnt = conn.execute("SELECT count(*) FROM pr_reviews").fetchone()[0]
            conn.close()
            if cnt >= expected_count:
                return
            time.sleep(0.05)
        self.fail(f"Timed out waiting for {expected_count} reviewed PRs")

    def test_max_worker_enforced_across_overlapping_cycles(self):
        # Cycle 1 has PRs 1 and 2 (both take 0.4s); Cycle 2 runs immediately while
        # Cycle 1's workers are still alive and tries to launch PRs 3 and 4.
        # Global MAX_WORKER=2 must never allow >2 concurrent workers across cycles.
        cycle1_prs = [
            {"number": pr, "headRefOid": self.pr_oids[pr], "headRefName": f"pr-{pr}", "baseRefName": "main"}
            for pr in (1, 2)
        ]
        cycle2_prs = [
            {"number": pr, "headRefOid": self.pr_oids[pr], "headRefName": f"pr-{pr}", "baseRefName": "main"}
            for pr in (1, 2, 3, 4)
        ]
        authors = json.dumps({str(i): "MEMBER" for i in (1, 2, 3, 4)})

        p1_log = self.dir / "p1.log"
        t0 = time.monotonic()
        with open(p1_log, "w") as fh:
            p1 = subprocess.run(
                ["bash", str(ROOT / "scripts/review.sh")],
                env=self.base_env(
                    MAX_WORKER="2",
                    TEST_WORKER_SLEEP="0.6",
                    TEST_PR_LIST_JSON=json.dumps(cycle1_prs),
                    TEST_AUTHOR_MAP=authors,
                ),
                stdout=fh, stderr=subprocess.STDOUT, timeout=15,
            )
        p1_elapsed = time.monotonic() - t0
        self.assertEqual(p1.returncode, 0, p1_log.read_text())
        # Cycle 1 must exit promptly without waiting for its 2 background workers (0.6s)
        self.assertLess(p1_elapsed, 0.5, "review.sh blocked waiting for trailing workers")

        # Immediately launch Cycle 2 while Cycle 1's 2 workers are still holding slots
        p2_log = self.dir / "p2.log"
        with open(p2_log, "w") as fh:
            p2 = subprocess.run(
                ["bash", str(ROOT / "scripts/review.sh")],
                env=self.base_env(
                    MAX_WORKER="2",
                    TEST_WORKER_SLEEP="0.25",
                    TEST_PR_LIST_JSON=json.dumps(cycle2_prs),
                    TEST_AUTHOR_MAP=authors,
                ),
                stdout=fh, stderr=subprocess.STDOUT, timeout=15,
            )
        self.assertEqual(p2.returncode, 0, p2_log.read_text())
        self.wait_for_reviews(4)

        events = [json.loads(line) for line in self.events_file.read_text().splitlines()]
        peak_active = max(e["active"] for e in events)
        self.assertLessEqual(peak_active, 2, f"MAX_WORKER=2 exceeded across cycles: {events}")
        # Verify gh pr list passed --limit 1000
        gh_calls = [json.loads(line) for line in self.gh_log.read_text().splitlines()]
        pr_list_calls = [c for c in gh_calls if c[:2] == ["pr", "list"]]
        self.assertTrue(all("--limit" in c and "1000" in c for c in pr_list_calls))

    def test_bulk_db_skip_author_whitespace_and_fail_closed(self):
        # Pre-populate PRs 1, 2, 3 as already reviewed at current OIDs
        conn = sqlite3.connect(self.db_path)
        for pr in (1, 2, 3):
            conn.execute(
                "INSERT INTO pr_reviews(repo, pr_number, head_oid) VALUES (?, ?, ?)",
                ("org/repo", pr, self.pr_oids[pr]),
            )
        conn.commit()
        conn.close()

        # PR 4 has author "MEMBER" (allowed even with spaces around commas in config),
        # PR 5 has empty author (simulated API failure -> MUST be rejected fail-closed),
        # PR 6 has author "NONE" (rejected).
        prs = [
            {"number": pr, "headRefOid": self.pr_oids[pr], "headRefName": f"pr-{pr}", "baseRefName": "main"}
            for pr in (1, 2, 3, 4, 5, 6)
        ]
        authors = json.dumps({"4": "MEMBER", "5": "", "6": "NONE"})

        res = subprocess.run(
            ["bash", str(ROOT / "scripts/review.sh")],
            env=self.base_env(
                ALLOWED_AUTHOR_ASSOCIATIONS="COLLABORATOR, MEMBER, OWNER",
                TEST_PR_LIST_JSON=json.dumps(prs),
                TEST_AUTHOR_MAP=authors,
                TEST_WORKER_SLEEP="0.1",
            ),
            capture_output=True, text=True, timeout=15,
        )
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.wait_for_reviews(4)  # 3 pre-existing + PR 4 only
        time.sleep(0.2)

        conn = sqlite3.connect(self.db_path)
        reviewed = {r[0] for r in conn.execute("SELECT pr_number FROM pr_reviews").fetchall()}
        conn.close()
        self.assertEqual(reviewed, {1, 2, 3, 4})

        # Confirm gh api was NEVER called for already-reviewed PRs 1, 2, 3
        gh_calls = [json.loads(line) for line in self.gh_log.read_text().splitlines()]
        api_calls = [c[1] for c in gh_calls if c[:1] == ["api"]]
        for skipped in (1, 2, 3):
            self.assertNotIn(f"repos/org/repo/pulls/{skipped}", api_calls)

    def test_stale_workspace_wiped_exact_oid_checked_out_and_metrics_cleaned_on_clean_pr(self):
        # Leave behind a dirty stale PR workspace before running review_pr.sh
        stale_ws = self.app_dir / "target-repo-org_repo-2"
        stale_ws.mkdir()
        (stale_ws / "STALE_DIRTY_FILE").write_text("leftover from crash")

        pr_view = {"number": 2, "headRefOid": self.pr_oids[2], "headRefName": "pr-2", "baseRefName": "main"}
        res = subprocess.run(
            ["bash", str(ROOT / "scripts/review_pr.sh"), "org/repo", "2"],
            env=self.base_env(
                TEST_PR_VIEW_JSON=json.dumps(pr_view),
                TEST_WRITE_REPORT="0",  # Simulate verifier deleting report on clean PR
                TEST_WORKER_SLEEP="0.05",
            ),
            capture_output=True, text=True, timeout=15,
        )
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

        events = [json.loads(line) for line in self.events_file.read_text().splitlines()]
        self.assertEqual(len(events), 2)
        ev = events[0]
        self.assertFalse(ev["dirty_exists"], "Stale workspace was not wiped before cloning")
        self.assertFalse(ev["nested_exists"], "Repo was nested inside stale workspace")
        self.assertEqual(ev["head"], self.pr_oids[2])
        self.assertEqual(ev["origin_url"], str(self.remote_git))
        self.assertFalse(ev["prompt_has_secret"], "DB_PASSPHRASE leaked into rendered prompt")
        # Verify PR_METRICS was cleaned up even though PR_REPORT did not exist
        self.assertEqual(list(self.tmp_dir.glob("metrics_*")), [])
        self.assertFalse(stale_ws.exists())

    def test_review_pr_rejects_non_numeric_pr(self):
        res = subprocess.run(
            ["bash", str(ROOT / "scripts/review_pr.sh"), "org/repo", "abc"],
            env=self.base_env(),
            capture_output=True, text=True, timeout=10,
        )
        self.assertNotEqual(res.returncode, 0)


if __name__ == "__main__":
    unittest.main()

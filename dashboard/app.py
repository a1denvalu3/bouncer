#!/usr/bin/env python3
"""
Bouncer report dashboard — read-only web UI over the encrypted SQLCipher database.

Uses only the Python standard library. Queries are executed through the
`sqlcipher` CLI (already installed in the Bouncer image), mirroring the
approach in scripts/db_helper.sh. Text columns are selected as hex() and
decoded here, so arbitrary report content can never corrupt the output
framing.

Environment:
  DB_PASSPHRASE   (required) SQLCipher key for the database
  DB_PATH         path to bouncer.db          (default: /out/bouncer.db)
  DASHBOARD_PORT  port to listen on           (default: 5001)
  DASHBOARD_HOST  interface to bind           (default: 0.0.0.0)
  DASHBOARD_TOKEN optional bearer token; when set, all requests must send
                  `Authorization: Bearer <token>` (recommended — reports
                  contain sensitive vulnerability details)
"""

import hmac
import json
import os
import subprocess
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse

DB_PATH = os.environ.get("DB_PATH", "/out/bouncer.db")
PASSPHRASE = os.environ.get("DB_PASSPHRASE", "")
PORT = int(os.environ.get("DASHBOARD_PORT", "5001"))
HOST = os.environ.get("DASHBOARD_HOST", "0.0.0.0")
TOKEN = os.environ.get("DASHBOARD_TOKEN", "")
BUSY_TIMEOUT_MS = int(os.environ.get("DB_BUSY_TIMEOUT_MS", "5000"))

STATIC_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "static")

# Cache whether a given DB file (by path + device/inode) needs SQLCipher 3.x
# compatibility mode so v3 databases do not waste a full 256k-iteration PBKDF2
# v4 failure on every request.
_compat_lock = threading.Lock()
_compat_cache = {}


class DatabaseError(Exception):
    pass


def _db_file_key():
    try:
        st = os.stat(DB_PATH)
        return (DB_PATH, st.st_dev, st.st_ino)
    except OSError:
        return (DB_PATH, None, None)


def run_sql(query):
    """Run a read-only query against the encrypted DB and return stdout.

    PRAGMA key and the SQL script are streamed via stdin so DB_PASSPHRASE never
    appears in /proc/<pid>/cmdline. The database may be in SQLCipher 3.x format
    (created by older Bouncer images whose Debian base shipped sqlcipher 3.x).
    SQLCipher 4.x clients reject such files with "file is not a database" unless
    compatibility mode is enabled, so on that specific error we retry with
    cipher_compatibility = 3 (the pragma must come *after* PRAGMA key) and cache
    which mode succeeded for this database file.
    """
    if not PASSPHRASE:
        raise DatabaseError("DB_PASSPHRASE is not set")
    if not os.path.isfile(DB_PATH):
        raise DatabaseError(f"database not found at {DB_PATH}")
    key = PASSPHRASE.replace("'", "''")
    file_key = _db_file_key()
    with _compat_lock:
        prefer_v3 = _compat_cache.get(file_key, False)

    modes = [True, False] if prefer_v3 else [False, True]
    last_err = "sqlcipher query failed"
    for use_v3 in modes:
        lines = [
            f".timeout {BUSY_TIMEOUT_MS}",
            f"PRAGMA key = '{key}';",
        ]
        if use_v3:
            lines.append("PRAGMA cipher_compatibility = 3;")
        lines.append("PRAGMA query_only = ON;")
        lines.append(query)
        sql_input = "\n".join(lines) + "\n"

        cmd = ["sqlcipher", "-bail", "-batch", "-list", "-noheader", DB_PATH]
        try:
            result = subprocess.run(
                cmd, input=sql_input, capture_output=True, text=True, timeout=30
            )
        except FileNotFoundError as exc:
            raise DatabaseError("sqlcipher CLI is not installed") from exc
        if result.returncode == 0:
            with _compat_lock:
                _compat_cache[file_key] = use_v3
            return result.stdout
        last_err = result.stderr.strip() or last_err
        if "file is not a database" not in result.stderr:
            break  # not a cipher-format problem — don't retry
    raise DatabaseError(last_err)


def unhex(value):
    """Decode a hex()-encoded column back to text ('' stays '')."""
    if not value:
        return ""
    try:
        return bytes.fromhex(value).decode("utf-8", errors="replace")
    except ValueError:
        return ""


def _parse_report_row(parts):
    rid, repo_hex, pr, oid_hex, created, metrics_hex, text_len, head_hex = parts
    metrics_raw = unhex(metrics_hex)
    try:
        metrics = json.loads(metrics_raw) if metrics_raw else None
    except json.JSONDecodeError:
        metrics = {"raw": metrics_raw}
    return {
        "id": int(rid),
        "repo": unhex(repo_hex),
        "pr_number": int(pr),
        "head_oid": unhex(oid_hex),
        "created_at": created,
        "metrics": metrics,
        "report_size": int(text_len or 0),
        "report_head": unhex(head_hex),
    }


def fetch_reports_and_review_count():
    """Fetch all report summaries and the tracked PR count in one SQLCipher call."""
    out = run_sql(
        "SELECT 'C', count(*) FROM pr_reviews;\n"
        "SELECT 'R', id, hex(repo), pr_number, hex(COALESCE(head_oid, '')), "
        "created_at, hex(COALESCE(metrics_json, '')), "
        "COALESCE(length(report_text), 0), "
        "hex(substr(COALESCE(report_text, ''), 1, 1024)) "
        "FROM pr_reports ORDER BY created_at DESC, id DESC;"
    )
    reports = []
    reviews_tracked = 0
    for line in out.splitlines():
        if not line.strip() or line == "ok":
            continue
        parts = line.split("|")
        if parts[0] == "C" and len(parts) == 2:
            try:
                reviews_tracked = int(parts[1])
            except ValueError:
                reviews_tracked = 0
        elif parts[0] == "R" and len(parts) == 9:
            reports.append(_parse_report_row(parts[1:]))
    return reports, reviews_tracked


def fetch_reports():
    """All report rows, newest first. report_text itself is not included."""
    reports, _ = fetch_reports_and_review_count()
    return reports


def fetch_report(report_id):
    out = run_sql(
        f"SELECT id, hex(COALESCE(report_text, '')) FROM pr_reports "
        f"WHERE id = {int(report_id)};"
    )
    for line in out.splitlines():
        if line == "ok" or not line.strip():
            continue
        parts = line.split("|", 1)
        if len(parts) == 2:
            return unhex(parts[1].strip())
    return None


def fetch_ledgers():
    out = run_sql(
        "SELECT hex(repo), hex(COALESCE(ledger_text, '')), updated_at "
        "FROM backfill_ledger ORDER BY repo;"
    )
    ledgers = []
    for line in out.splitlines():
        if line == "ok" or not line.strip():
            continue
        parts = line.split("|")
        if len(parts) != 3:
            continue
        repo_hex, text_hex, updated = parts
        ledgers.append({
            "repo": unhex(repo_hex),
            "ledger_text": unhex(text_hex),
            "updated_at": updated,
        })
    return ledgers


def fetch_review_count():
    out = run_sql("SELECT count(*) FROM pr_reviews;")
    for line in out.splitlines():
        if line == "ok" or not line.strip():
            continue
        try:
            return int(line.strip())
        except ValueError:
            return 0
    return 0


class DashboardHandler(BaseHTTPRequestHandler):
    server_version = "BouncerDashboard/1.0"

    # Quieter logging: one line per request, like a normal access log
    def log_message(self, fmt, *args):
        sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))

    def _authorized(self):
        if not TOKEN:
            return True
        auth = self.headers.get("Authorization") or ""
        return hmac.compare_digest(auth, f"Bearer {TOKEN}")

    def _send_json(self, payload, status=200):
        body = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def _send_error_json(self, message, status):
        self._send_json({"error": message}, status=status)

    def do_GET(self):
        path = urlparse(self.path).path.rstrip("/") or "/"

        # The page itself is public so the browser can render the token
        # prompt; every /api/* route stays behind DASHBOARD_TOKEN.
        if path != "/" and not self._authorized():
            self._send_error_json("unauthorized", 401)
            return

        try:
            if path == "/":
                self._serve_index()
            elif path == "/api/health":
                self._send_json({"ok": True, "auth": bool(TOKEN)})
            elif path == "/api/reports":
                reports, reviews_tracked = fetch_reports_and_review_count()
                self._send_json({
                    "reports": reports,
                    "reviews_tracked": reviews_tracked,
                })
            elif path.startswith("/api/reports/"):
                report_id = path.rsplit("/", 1)[-1]
                if not report_id.isdigit():
                    self._send_error_json("invalid report id", 400)
                    return
                text = fetch_report(int(report_id))
                if text is None:
                    self._send_error_json("report not found", 404)
                    return
                self._send_json({"id": int(report_id), "report_text": text})
            elif path == "/api/ledgers":
                self._send_json({"ledgers": fetch_ledgers()})
            else:
                self._send_error_json("not found", 404)
        except DatabaseError as exc:
            self._send_error_json(str(exc), 503)
        except subprocess.TimeoutExpired:
            self._send_error_json("database query timed out", 504)

    def _serve_index(self):
        index_path = os.path.join(STATIC_DIR, "index.html")
        try:
            with open(index_path, "rb") as fh:
                body = fh.read()
        except OSError:
            self._send_error_json("dashboard assets missing", 500)
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)


def main():
    if not PASSPHRASE:
        print("ERROR: DB_PASSPHRASE environment variable is not set.", file=sys.stderr)
        sys.exit(1)
    server = ThreadingHTTPServer((HOST, PORT), DashboardHandler)
    server.daemon_threads = True
    print(f"Bouncer dashboard listening on http://{HOST}:{PORT} (db: {DB_PATH})")
    if not TOKEN:
        print("WARNING: DASHBOARD_TOKEN is not set — the dashboard is "
              "unauthenticated. Reports may contain sensitive findings.",
              file=sys.stderr)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()

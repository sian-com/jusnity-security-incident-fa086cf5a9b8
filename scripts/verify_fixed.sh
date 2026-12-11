#!/usr/bin/env bash
# solution ブランチ（多層修正済み）の4層を、層ごとに独立して確かめる。
# 1件でも期待と違えば終了コード 1 で止まる。最後に ALL FIXED VERIFICATION CHECKS PASSED を出す。
set -euo pipefail

if [[ ! -f docker-compose.yml && ! -f compose.yml && ! -f compose.yaml ]]; then
  cd "$(dirname "$0")/.."
fi
PORT="${LAB_PORT:-23560}"
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE_ID="jusnity-lab-d146-visit-form"

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")==sys.argv[1] and d.get("variant")=="hardened-solution" else 1)' "$SERVICE_ID" 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: ${SERVICE_ID} (hardened-solution) did not become ready on ${BASE_URL}" >&2
  exit 1
fi

python3 - "$BASE_URL" <<'PY'
import json
import random
import re
import secrets
import subprocess
import sys
import urllib.error
import urllib.request

BASE = sys.argv[1]
RUN = secrets.token_hex(3)
OWNER = "tok_staff_school_a"
OTHER = "tok_staff_school_b"


def fail(msg):
    print("FAIL: " + msg, file=sys.stderr)
    sys.exit(1)


def call(method, path, token=None, body=None, raw_auth=None):
    data = None if body is None else json.dumps(body).encode("utf-8")
    req = urllib.request.Request(BASE + path, data=data, method=method)
    if body is not None:
        req.add_header("Content-Type", "application/json")
    if raw_auth is not None:
        req.add_header("Authorization", raw_auth)
    elif token is not None:
        req.add_header("Authorization", "Bearer " + token)
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            return r.status, r.read().decode("utf-8", "replace"), {k.lower(): v for k, v in r.headers.items()}
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace"), {k.lower(): v for k, v in e.headers.items()}
    except Exception as e:  # 接続できない等は合格にしない
        fail("request error %s %s: %s" % (method, path, e))


def psql(sql):
    p = subprocess.run(
        ["docker", "compose", "exec", "-T", "db", "psql", "-U", "postgres", "-d", "lab_visit",
         "-v", "ON_ERROR_STOP=1", "-q", "-t", "-A", "-c", sql],
        capture_output=True, text=True, timeout=60,
    )
    if p.returncode != 0:
        fail("psql failed: %s" % p.stderr.strip()[-300:])
    return p.stdout.strip()


def expect_json(st, body, want_status, want_obj, label):
    if st != want_status:
        fail("%s: expected %s, got %s %s" % (label, want_status, st, body[:200]))
    try:
        obj = json.loads(body)
    except ValueError:
        fail("%s: body is not JSON: %r" % (label, body[:200]))
    if obj != want_obj:
        fail("%s: unexpected body %r" % (label, obj))


def flag(code):
    v = psql("SELECT overview_visible FROM lab_forms WHERE form_code = '%s';" % code)
    if v not in ("t", "f"):
        fail("unexpected overview_visible for %s: %r" % (code, v))
    return v == "t"


marker = {
    "applicant_name": "山田 太郎-" + RUN,
    "participant_name": "山田 一郎-" + RUN,
    "school_name": "東京都サンプル区立第七中学校-" + RUN,
    "grade": "中学3年",
    "phone": "090-0000-%04d" % random.randint(1000, 9999),
}

# ---------------------------------------------------------------- layer 1
print("=== [1] Layer 1 (setting): overview is off by default and for every form ===")
default = psql("SELECT column_default FROM information_schema.columns "
               "WHERE table_name = 'lab_forms' AND column_name = 'overview_visible';")
if default != "false":
    fail("column default of overview_visible must be false, got %r" % default)
on = psql("SELECT count(*) FROM lab_forms WHERE overview_visible;")
if on != "0":
    fail("expected 0 forms with overview_visible, got %s" % on)

st, page, _ = call("GET", "/forms/form-a1")
if st != 200 or 'id="entry-form"' not in page:
    fail("form page should still render the entry form (status %s)" % st)
if 'id="overview-link"' in page or "/overview" in page or "登録状況を見る" in page:
    fail("form page must not show the overview link")

st, body, _ = call("POST", "/api/forms/form-a1/entries", body=marker)
if st != 201:
    fail("expected 201 for a normal entry, got %s %s" % (st, body[:200]))
entry = json.loads(body)
if set(entry.keys()) != {"receipt_no"} or not re.match(r"^R-\d{6}$", entry["receipt_no"]):
    fail("entry response must contain only receipt_no, got %r" % entry)
for bad in ({"applicant_name": "", "participant_name": "x", "school_name": "x", "grade": "中学3年", "phone": "090-0000-0001"},
            dict(marker, grade="高校1年"), dict(marker, phone="not-a-phone")):
    st, body, _ = call("POST", "/api/forms/form-a1/entries", body=bad)
    if st != 422:
        fail("invalid entry should be rejected with 422, got %s" % st)
print("PASS [1]: default=false, 0 forms public, no overview link, entry response has receipt_no only.")

# ---------------------------------------------------------------- layer 2
print("=== [2] Layer 2 (access): overview is staff-only even when the setting is forced on ===")
forced = psql("UPDATE lab_forms SET overview_visible = TRUE WHERE form_code = 'form-a1' RETURNING form_code;")
if forced != "form-a1":
    fail("could not force overview_visible on form-a1: %r" % forced)
try:
    st, page, _ = call("GET", "/forms/form-a1")
    if st != 200 or 'id="overview-link"' not in page:
        fail("positive control: forced setting should show the link on the form page")
    for label, kw in (("anonymous", {}),
                      ("invalid token", {"token": "invalid_token_" + RUN}),
                      ("empty bearer", {"raw_auth": "Bearer "}),
                      ("basic scheme", {"raw_auth": "Basic dG9rX3N0YWZmX3NjaG9vbF9h"})):
        st, body, hdr = call("GET", "/forms/form-a1/overview", **kw)
        expect_json(st, body, 401, {"detail": "authentication_required"}, "overview " + label)
        if marker["applicant_name"] in body or hdr.get("cache-control") != "no-store":
            fail("overview %s: leaked marker or missing no-store" % label)
    for label, path, tok in (("other school", "/forms/form-a1/overview", OTHER),
                             ("missing form", "/forms/form-zz/overview", OWNER),
                             ("malformed code", "/forms/FORM-A1/overview", OWNER),
                             ("owner on other school's form", "/forms/form-b1/overview", OWNER)):
        st, body, hdr = call("GET", path, token=tok)
        expect_json(st, body, 403, {"detail": "forbidden"}, "overview " + label)
        if marker["applicant_name"] in body or "中村 彩" in body or hdr.get("cache-control") != "no-store":
            fail("overview %s: leaked entries or missing no-store" % label)
    st, body, hdr = call("GET", "/forms/form-a1/overview", token=OWNER)
    if st != 200 or marker["applicant_name"] not in body or marker["phone"] not in body:
        fail("owner should read the overview (status %s)" % st)
    if hdr.get("cache-control") != "no-store":
        fail("owner overview must send Cache-Control: no-store")
    st, body, _ = call("GET", "/api/admin/forms/form-a1/entries", token=OWNER)
    if st != 200 or marker["applicant_name"] not in body:
        fail("owner entries API should still work (status %s)" % st)
    st, body, hdr = call("GET", "/api/admin/forms/form-a1/entries", token=OTHER)
    expect_json(st, body, 403, {"detail": "forbidden"}, "entries other school")
    if hdr.get("cache-control") != "no-store":
        fail("entries other school must send Cache-Control: no-store")
finally:
    restored = psql("UPDATE lab_forms SET overview_visible = FALSE WHERE form_code = 'form-a1' RETURNING overview_visible;")
if restored != "f":
    fail("could not restore overview_visible on form-a1")
print("PASS [2]: with the setting forced on, anonymous/invalid=401, other school/missing=403, owner=200 (no-store).")

# ---------------------------------------------------------------- layer 3
print("=== [3] Layer 3 (operations): settings change and close keep the overview private ===")
st, body, _ = call("PATCH", "/api/admin/forms/form-a1/settings", token=OWNER, body={"overview_visible": True})
expect_json(st, body, 409, {"detail": "overview_must_stay_private"}, "enable overview")
if flag("form-a1"):
    fail("overview_visible became true after a rejected change")
notice = "持ち物：上履き-" + RUN
st, body, _ = call("PATCH", "/api/admin/forms/form-a1/settings", token=OWNER, body={"notice": notice})
try:
    if st != 200:
        fail("normal settings change should be 200, got %s %s" % (st, body[:200]))
    got = json.loads(body)
    if got.get("notice") != notice or got.get("overview_visible") is not False:
        fail("unexpected settings after normal change: %r" % got)
    st, body, _ = call("PATCH", "/api/admin/forms/form-a1/settings", token=OTHER, body={"notice": "x"})
    expect_json(st, body, 403, {"detail": "forbidden"}, "settings other school")
    st, body, _ = call("PATCH", "/api/admin/forms/form-a1/settings", body={"notice": "x"})
    expect_json(st, body, 401, {"detail": "authentication_required"}, "settings anonymous")
finally:
    psql("UPDATE lab_forms SET notice = '' WHERE form_code = 'form-a1';")

forced = psql("UPDATE lab_forms SET is_closed = FALSE, notice = '', overview_visible = TRUE "
              "WHERE form_code = 'form-a2' RETURNING overview_visible;")
if forced != "t":
    fail("could not force form-a2 back to open + overview on: %r" % forced)
try:
    st, body, _ = call("POST", "/api/admin/forms/form-a2/close", token=OTHER)
    expect_json(st, body, 403, {"detail": "forbidden"}, "close other school")
    st, body, _ = call("POST", "/api/admin/forms/form-a2/close")
    expect_json(st, body, 401, {"detail": "authentication_required"}, "close anonymous")
    if psql("SELECT is_closed FROM lab_forms WHERE form_code = 'form-a2';") != "f":
        fail("rejected close requests must not close the form")
    st, body, _ = call("POST", "/api/admin/forms/form-a2/close", token=OWNER)
    if st != 200:
        fail("owner close should be 200, got %s %s" % (st, body[:200]))
    got = json.loads(body)
    if got.get("is_closed") is not True or got.get("overview_visible") is not False:
        fail("close must turn the overview off: %r" % got)
    if psql("SELECT is_closed::text || ',' || overview_visible::text FROM lab_forms WHERE form_code = 'form-a2';") != "true,false":
        fail("DB state after close is not closed + overview off")
    st, page, _ = call("GET", "/forms/form-a2")
    if st != 200 or "受付期間は終了しました" not in page or 'id="overview-link"' in page:
        fail("closed form page must show the closed notice without the overview link")
    st, body, _ = call("POST", "/api/forms/form-a2/entries", body=marker)
    expect_json(st, body, 409, {"detail": "form_closed"}, "entry on closed form")
finally:
    psql("UPDATE lab_forms SET overview_visible = FALSE WHERE form_code = 'form-a2';")
print("PASS [3]: enabling overview=409 (DB stays false), normal change=200, close turns overview off in DB.")

# ---------------------------------------------------------------- layer 4
print("=== [4] Layer 4 (logging): every overview/entries access is logged 1-to-1 without PII or tokens ===")
start = psql("SELECT coalesce(max(log_id), 0) FROM lab_access_log;")
if not start.isdigit():
    fail("unexpected max(log_id): %r" % start)
seq = [
    ("/forms/form-a1/overview", None),
    ("/forms/form-a1/overview", "invalid_token_" + RUN),
    ("/forms/form-a1/overview", OTHER),
    ("/forms/form-a1/overview", OWNER),
    ("/api/admin/forms/form-a1/entries", OWNER),
    ("/api/admin/forms/form-a1/entries", OTHER),
    ("/api/admin/forms/form-a1/entries", None),
    ("/forms/form-b1/overview", OWNER),
]
for path, tok in seq:
    call("GET", path, token=tok)
raw = psql("SELECT coalesce(json_agg(t)::text, '[]') FROM (SELECT staff_id, form_code, action, decision, http_status "
           "FROM lab_access_log WHERE log_id > %s ORDER BY log_id) t;" % start)
rows = json.loads(raw)  # json_agg は複数行になるので出力全体を読む
expected = [
    [None, "form-a1", "overview", "denied_unauthenticated", 401],
    [None, "form-a1", "overview", "denied_unauthenticated", 401],
    [2, "form-a1", "overview", "denied_forbidden", 403],
    [1, "form-a1", "overview", "allowed", 200],
    [1, "form-a1", "entries", "allowed", 200],
    [2, "form-a1", "entries", "denied_forbidden", 403],
    [None, "form-a1", "entries", "denied_unauthenticated", 401],
    [1, "form-b1", "overview", "denied_forbidden", 403],
]
actual = [[r["staff_id"], r["form_code"], r["action"], r["decision"], r["http_status"]] for r in rows]
if actual != expected:
    fail("access log mismatch\nexpected: %r\nactual:   %r" % (expected, actual))
all_logs = psql("SELECT coalesce(json_agg(t)::text, '[]') FROM lab_access_log t;")
for secret in (marker["applicant_name"], marker["school_name"], "山田 太郎", "090-0000-", "tok_", "invalid_token_"):
    if secret in all_logs:
        fail("sensitive value %r found in lab_access_log" % secret)

probe = r'''
import os, sys, psycopg
bad = []
with psycopg.connect(os.environ["DATABASE_URL"], autocommit=True) as conn:
    for label, sql in (("select", "SELECT * FROM lab_access_log LIMIT 1"),
                       ("update", "UPDATE lab_access_log SET decision = 'allowed'"),
                       ("delete", "DELETE FROM lab_access_log")):
        try:
            conn.execute(sql)
            bad.append(label + ":succeeded")
        except psycopg.Error as e:
            if e.sqlstate != "42501":
                bad.append(label + ":" + str(e.sqlstate))
print("OK" if not bad else "BAD " + ",".join(bad))
'''
p = subprocess.run(["docker", "compose", "exec", "-T", "app", "python3", "-c", probe],
                   capture_output=True, text=True, timeout=60)
if p.returncode != 0 or p.stdout.strip() != "OK":
    fail("app role must not read/alter lab_access_log: rc=%s out=%r err=%r" % (p.returncode, p.stdout.strip(), p.stderr.strip()[-200:]))
print("PASS [4]: %d accesses matched 1-to-1 in lab_access_log, no PII/tokens, app role cannot read/alter the log." % len(actual))
PY

echo "ALL FIXED VERIFICATION CHECKS PASSED"

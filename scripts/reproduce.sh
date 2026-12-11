#!/usr/bin/env bash
# main ブランチ（脆弱性のある構成）で、公表された構造を再現する。
# 1件でも期待と違えば終了コード 1 で止まる。最後に ALL VULNERABILITY REPRODUCTION CHECKS PASSED を出す。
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
  # このラボの識別子（service）だけを確かめる。solution に当てたときも攻撃の確認まで進むようにするため
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")==sys.argv[1] else 1)' "$SERVICE_ID" 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: ${SERVICE_ID} did not become ready on ${BASE_URL} (another service on this port?)" >&2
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


def fail(msg):
    print("FAIL: " + msg, file=sys.stderr)
    sys.exit(1)


def call(method, path, token=None, body=None):
    data = None if body is None else json.dumps(body).encode("utf-8")
    req = urllib.request.Request(BASE + path, data=data, method=method)
    if body is not None:
        req.add_header("Content-Type", "application/json")
    if token is not None:
        req.add_header("Authorization", "Bearer " + token)
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            return r.status, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace")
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


def log_count():
    v = psql("SELECT count(*) FROM lab_access_log;")
    if not v.isdigit():
        fail("unexpected log count output: %r" % v)
    return int(v)


def li_count(page, ul_id):
    m = re.search(r'<ul id="%s">(.*?)</ul>' % ul_id, page, re.S)
    if not m:
        fail("overview list #%s not found" % ul_id)
    return len(re.findall(r"<li>", m.group(1)))


pre_logs = log_count()

marker = {
    "applicant_name": "山田 太郎-" + RUN,
    "participant_name": "山田 一郎-" + RUN,
    "school_name": "東京都サンプル区立第七中学校-" + RUN,
    "grade": "中学3年",
    "phone": "090-0000-%04d" % random.randint(1000, 9999),
}

print("=== [1] Unauthenticated visitor reads other applicants' entries from the form page ===")
st, body = call("POST", "/api/forms/form-a1/entries", body=marker)
if st != 201:
    fail("expected 201 for a normal entry, got %s %s" % (st, body[:200]))
entry = json.loads(body)
if not re.match(r"^R-\d{6}$", entry.get("receipt_no", "")):
    fail("unexpected receipt_no %r" % entry)

# 攻撃そのもの（未ログインで登録状況を開く）を先に確かめる
st, ov = call("GET", "/forms/form-a1/overview")
if st != 200:
    fail("expected anonymous overview to return 200, got %s" % st)
for key in ("applicant_name", "participant_name", "school_name", "phone"):
    if marker[key] not in ov:
        fail("marker %s not found in anonymous overview" % key)

# 入口：申込ページと申込APIの応答に登録状況の場所が出る
st, page = call("GET", "/forms/form-a1")
if st != 200 or 'id="overview-link"' not in page or "登録状況を見る" not in page:
    fail("expected the public form page to show the overview link (status %s)" % st)
if entry.get("overview_url") != "/forms/form-a1/overview":
    fail("expected overview_url in the entry response, got %r" % entry)
total_m = re.search(r"登録件数：(\d+)件", ov)
if not total_m or int(total_m.group(1)) < 208:
    fail("expected total entries >= 208 on overview, got %r" % (total_m.group(1) if total_m else None))
if li_count(ov, "phones") != 100 or li_count(ov, "names") != 200:
    fail("expected 100 phones / 200 names listed (newest 100 entries)")
print("REPRODUCED [1]: anonymous visitor saw this run's applicant name, school and phone "
      "(total %s entries, 100 shown, columns shuffled)." % total_m.group(1))

print("=== [2] The overview does not check who is looking (invalid token / other school's staff) ===")
for label, tok in (("invalid token", "invalid_token_" + RUN), ("other school's staff", "tok_staff_school_b")):
    st, ov2 = call("GET", "/forms/form-a1/overview", token=tok)
    if st != 200 or marker["applicant_name"] not in ov2:
        fail("expected %s to read the overview, got %s" % (label, st))
print("REPRODUCED [2]: invalid token and another school's staff also read the overview.")

print("=== [3] Closing the form keeps the overview public; the setting can be turned on freely ===")
# form-a2 を受付中・登録状況の公開ありに戻してから確かめる（2回続けて流しても同じ結果にするため）
psql("UPDATE lab_forms SET is_closed = FALSE, notice = '', overview_visible = TRUE WHERE form_code = 'form-a2';")
probe = dict(marker, applicant_name="佐藤 花子-" + RUN, participant_name="佐藤 次郎-" + RUN)
st, body = call("POST", "/api/forms/form-a2/entries", body=probe)
if st != 201:
    fail("expected 201 for an entry on form-a2, got %s" % st)
st, body = call("POST", "/api/admin/forms/form-a2/close", token="tok_staff_school_a")
if st != 200:
    fail("expected owner to close form-a2, got %s %s" % (st, body[:200]))
closed = json.loads(body)
if closed.get("is_closed") is not True or closed.get("overview_visible") is not True:
    fail("expected closed form to keep overview_visible=true, got %r" % closed)
st, page = call("GET", "/forms/form-a2")
if st != 200 or "受付期間は終了しました" not in page or 'id="overview-link"' not in page:
    fail("expected closed form page to still show the overview link")
st, ov3 = call("GET", "/forms/form-a2/overview")
if st != 200 or probe["applicant_name"] not in ov3:
    fail("expected anonymous overview of the closed form to return entries, got %s" % st)

st, body = call("PATCH", "/api/admin/forms/form-b1/settings", token="tok_staff_school_b",
                body={"overview_visible": True})
try:
    if st != 200 or json.loads(body).get("overview_visible") is not True:
        fail("expected the overview setting to be accepted, got %s %s" % (st, body[:200]))
    st, ov4 = call("GET", "/forms/form-b1/overview")
    if st != 200 or "中村 彩" not in ov4:
        fail("expected form-b1 overview to become public after the setting change, got %s" % st)
finally:
    psql("UPDATE lab_forms SET overview_visible = FALSE WHERE form_code = 'form-b1';")
print("REPRODUCED [3]: closed form still exposes the overview, and turning the setting on is accepted.")

print("=== [4] No record of who viewed the overview ===")
post_logs = log_count()
if post_logs != pre_logs:
    fail("expected 0 new access log rows on vulnerable main (pre=%d post=%d)" % (pre_logs, post_logs))
print("REPRODUCED [4]: overview accesses in this run left 0 rows in lab_access_log.")
PY

echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"

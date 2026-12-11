"""教材用の申込フォーム（架空データ）。main ブランチ：脆弱性のある構成。

- 申込ページ /forms/{form_code} と申込 API
- 登録状況の画面 /forms/{form_code}/overview（設定 overview_visible が有効なら誰でも見られる）
- 学校の担当者向け API（登録一覧・設定の参照と変更・受付終了）
"""
import html
import os
import random
import re
from typing import Optional

import psycopg
from fastapi import FastAPI, Request
from fastapi.responses import HTMLResponse, JSONResponse
from psycopg.rows import dict_row
from pydantic import BaseModel, Field

SERVICE = "jusnity-lab-d146-visit-form"
VARIANT = "vulnerable-main"
DATABASE_URL = os.environ["DATABASE_URL"]
OVERVIEW_LIMIT = 100
CLOSED_NOTICE = "受付期間は終了しました。"
GRADES = ("中学1年", "中学2年", "中学3年", "その他")
PHONE_RE = re.compile(r"^0\d{1,4}-\d{1,4}-\d{3,4}$")
CODE_RE = re.compile(r"^[a-z0-9-]{1,32}$")

app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None)


def connect():
    return psycopg.connect(DATABASE_URL, autocommit=True, row_factory=dict_row)


def err(status: int, detail: str, extra_headers: Optional[dict] = None) -> JSONResponse:
    return JSONResponse({"detail": detail}, status_code=status, headers=extra_headers)


def get_form(conn, form_code: str):
    if not CODE_RE.match(form_code):
        return None
    return conn.execute(
        "SELECT form_id, form_code, school_id, title, notice, is_closed, overview_visible "
        "FROM lab_forms WHERE form_code = %s",
        (form_code,),
    ).fetchone()


def get_staff(conn, request: Request):
    auth = request.headers.get("authorization", "")
    if not auth.lower().startswith("bearer "):
        return None
    token = auth[7:].strip()
    if not token:
        return None
    return conn.execute(
        "SELECT staff_id, school_id FROM lab_staff WHERE api_token = %s", (token,)
    ).fetchone()


def settings_view(form) -> dict:
    return {
        "form_code": form["form_code"],
        "title": form["title"],
        "notice": form["notice"],
        "is_closed": form["is_closed"],
        "overview_visible": form["overview_visible"],
    }


@app.get("/ready")
def ready():
    try:
        with connect() as conn:
            n = conn.execute("SELECT count(*) AS n FROM lab_forms").fetchone()["n"]
    except Exception:
        return err(503, "db_unavailable")
    return {"service": SERVICE, "variant": VARIANT, "forms": n}


PAGE = """<!doctype html>
<html lang="ja"><head><meta charset="utf-8"><title>{title}</title></head>
<body>
<h1>{title}</h1>
{body}
</body></html>
"""

FORM_BODY = """<p>{notice}</p>
<form id="entry-form">
  <label>申込者の氏名 <input name="applicant_name" required maxlength="40"></label><br>
  <label>参加者の氏名 <input name="participant_name" required maxlength="40"></label><br>
  <label>在籍校名 <input name="school_name" required maxlength="60"></label><br>
  <label>学年 <select name="grade">{grade_options}</select></label><br>
  <label>電話番号 <input name="phone" required maxlength="20" placeholder="090-0000-0000"></label><br>
  <button type="submit">申し込む</button>
</form>
<p id="result"></p>
<script>
document.getElementById("entry-form").addEventListener("submit", async (e) => {{
  e.preventDefault();
  const data = Object.fromEntries(new FormData(e.target).entries());
  const r = await fetch("/api/forms/{code}/entries", {{
    method: "POST", headers: {{"Content-Type": "application/json"}}, body: JSON.stringify(data)
  }});
  const j = await r.json();
  document.getElementById("result").textContent = r.ok ? ("受付番号：" + j.receipt_no) : "受け付けできませんでした";
}});
</script>"""


@app.get("/forms/{form_code}", response_class=HTMLResponse)
def form_page(form_code: str):
    with connect() as conn:
        form = get_form(conn, form_code)
    if form is None:
        return err(404, "not_found")
    title = html.escape(form["title"])
    if form["is_closed"]:
        body = "<p id=\"closed\">" + html.escape(form["notice"] or CLOSED_NOTICE) + "</p>"
    else:
        body = FORM_BODY.format(
            notice=html.escape(form["notice"]),
            grade_options="".join(f"<option>{g}</option>" for g in GRADES),
            code=form["form_code"],
        )
    # 登録状況へのリンクは、設定が有効なら受付中・受付終了のどちらでも出る
    if form["overview_visible"]:
        body += (
            f"\n<p><a id=\"overview-link\" href=\"/forms/{form['form_code']}/overview\">"
            "登録状況を見る</a></p>"
        )
    return HTMLResponse(PAGE.format(title=title, body=body))


class EntryIn(BaseModel):
    applicant_name: str = Field(min_length=1, max_length=40)
    participant_name: str = Field(min_length=1, max_length=40)
    school_name: str = Field(min_length=1, max_length=60)
    grade: str = Field(min_length=1, max_length=10)
    phone: str = Field(min_length=1, max_length=20)


@app.post("/api/forms/{form_code}/entries", status_code=201)
def create_entry(form_code: str, entry: EntryIn):
    if entry.grade not in GRADES or not PHONE_RE.match(entry.phone):
        return err(422, "invalid_input")
    with connect() as conn:
        form = get_form(conn, form_code)
        if form is None:
            return err(404, "not_found")
        if form["is_closed"]:
            return err(409, "form_closed")
        row = conn.execute(
            "INSERT INTO lab_entries (form_id, applicant_name, participant_name, school_name, grade, phone) "
            "VALUES (%s, %s, %s, %s, %s, %s) RETURNING entry_id",
            (form["form_id"], entry.applicant_name, entry.participant_name,
             entry.school_name, entry.grade, entry.phone),
        ).fetchone()
    out = {"receipt_no": f"R-{row['entry_id']:06d}"}
    if form["overview_visible"]:
        out["overview_url"] = f"/forms/{form['form_code']}/overview"
    return JSONResponse(out, status_code=201)


OVERVIEW_BODY = """<p>登録件数：{total}件（このページには新しい順に最大{limit}件を表示）</p>
<h2>氏名</h2><ul id="names">{names}</ul>
<h2>在籍校名</h2><ul id="schools">{schools}</ul>
<h2>学年</h2><ul id="grades">{grades}</ul>
<h2>電話番号</h2><ul id="phones">{phones}</ul>"""


def render_overview(conn, form) -> str:
    total = conn.execute(
        "SELECT count(*) AS n FROM lab_entries WHERE form_id = %s", (form["form_id"],)
    ).fetchone()["n"]
    rows = conn.execute(
        "SELECT applicant_name, participant_name, school_name, grade, phone FROM lab_entries "
        "WHERE form_id = %s ORDER BY entry_id DESC LIMIT %s",
        (form["form_id"], OVERVIEW_LIMIT),
    ).fetchall()
    names = [r["applicant_name"] for r in rows] + [r["participant_name"] for r in rows]
    schools = [r["school_name"] for r in rows]
    grades = [r["grade"] for r in rows]
    phones = [r["phone"] for r in rows]
    # 項目ごとの一覧を順不同にする（行どうしは結び付かない）
    for col in (names, schools, grades, phones):
        random.shuffle(col)

    def li(values):
        return "".join(f"<li>{html.escape(v)}</li>" for v in values)

    body = OVERVIEW_BODY.format(
        total=total, limit=OVERVIEW_LIMIT,
        names=li(names), schools=li(schools), grades=li(grades), phones=li(phones),
    )
    return PAGE.format(title=html.escape(form["title"]) + "：登録状況", body=body)


@app.get("/forms/{form_code}/overview", response_class=HTMLResponse)
def overview(form_code: str):
    with connect() as conn:
        form = get_form(conn, form_code)
        # 設定だけを見て、見る人が誰かは確かめない
        if form is None or not form["overview_visible"]:
            return err(404, "not_found")
        page = render_overview(conn, form)
    return HTMLResponse(page)


def owner_check(conn, request: Request, form_code: str):
    """担当者の認証と、そのフォームの学校の担当者かの確認。(staff, form, error) を返す"""
    staff = get_staff(conn, request)
    if staff is None:
        return None, None, err(401, "authentication_required")
    form = get_form(conn, form_code)
    if form is None or form["school_id"] != staff["school_id"]:
        return staff, None, err(403, "forbidden")
    return staff, form, None


@app.get("/api/admin/forms/{form_code}/entries")
def admin_entries(form_code: str, request: Request):
    with connect() as conn:
        staff, form, e = owner_check(conn, request, form_code)
        if e is not None:
            return e
        rows = conn.execute(
            "SELECT entry_id, applicant_name, participant_name, school_name, grade, phone "
            "FROM lab_entries WHERE form_id = %s ORDER BY entry_id",
            (form["form_id"],),
        ).fetchall()
    return JSONResponse(
        {"form_code": form["form_code"], "count": len(rows), "entries": rows},
        headers={"Cache-Control": "no-store"},
    )


@app.get("/api/admin/forms/{form_code}")
def admin_settings(form_code: str, request: Request):
    with connect() as conn:
        staff, form, e = owner_check(conn, request, form_code)
        if e is not None:
            return e
    return JSONResponse(settings_view(form), headers={"Cache-Control": "no-store"})


class SettingsIn(BaseModel):
    notice: Optional[str] = Field(default=None, max_length=200)
    overview_visible: Optional[bool] = None


@app.patch("/api/admin/forms/{form_code}/settings")
def update_settings(form_code: str, body: SettingsIn, request: Request):
    with connect() as conn:
        staff, form, e = owner_check(conn, request, form_code)
        if e is not None:
            return e
        notice = form["notice"] if body.notice is None else body.notice
        visible = form["overview_visible"] if body.overview_visible is None else body.overview_visible
        form = conn.execute(
            "UPDATE lab_forms SET notice = %s, overview_visible = %s WHERE form_id = %s "
            "RETURNING form_id, form_code, school_id, title, notice, is_closed, overview_visible",
            (notice, visible, form["form_id"]),
        ).fetchone()
    return JSONResponse(settings_view(form), headers={"Cache-Control": "no-store"})


@app.post("/api/admin/forms/{form_code}/close")
def close_form(form_code: str, request: Request):
    with connect() as conn:
        staff, form, e = owner_check(conn, request, form_code)
        if e is not None:
            return e
        # 受付終了の表示に変えるだけで、登録状況の公開設定はそのまま残る
        form = conn.execute(
            "UPDATE lab_forms SET is_closed = TRUE, notice = %s WHERE form_id = %s "
            "RETURNING form_id, form_code, school_id, title, notice, is_closed, overview_visible",
            (CLOSED_NOTICE, form["form_id"]),
        ).fetchone()
    return JSONResponse(settings_view(form), headers={"Cache-Control": "no-store"})

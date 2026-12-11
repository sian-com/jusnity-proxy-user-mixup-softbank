"""回線認証のプロキシ（教材用の架空サービス・多層修正済み）。

端末が送る回線の鍵（X-Lab-Sim-Key）から回線を引き、バックエンドへ X-Lab-Line-Id を付けて中継する。

- 層1（識別）：回線と要求番号は、その要求の処理の中だけの変数に置く（要求をまたいで共有しない）。
- 層2（整合性）：応答の本文の subject_line_id とヘッダー（X-Lab-Subject-Line・X-Lab-Request-Id）が、
  要求に付けた回線・要求番号と一致するときだけ中身を返す。違えば 502 で止める。
- 層3（監視）：不一致を見つけたら、個人情報を含めずに lab_proxy_alerts へ記録し、ログに ALERT を出す。
- 層4（構成）：利用者が送った x-lab-* ヘッダーは中継しない（回線の鍵はプロキシの中だけで使う）。
"""
import json
import os
import re
import time
import urllib.error
import urllib.request
import uuid

import psycopg
from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse, Response

DATABASE_URL = os.environ["PROXY_DATABASE_URL"]
UPSTREAM = os.environ.get("LAB_UPSTREAM", "http://api:8000")
# 回線属性の照会や上流への接続準備にかかる時間を模した待ち（ミリ秒）。main と同じ条件のまま直す
HOLD_SECONDS = float(os.environ.get("LAB_PROXY_HOLD_MS", "120")) / 1000.0
SERVICE = "jusnity-line-portal-lab"
VARIANT = "hardened-solution"
NO_STORE = {"Cache-Control": "no-store"}
_SAFE_TOKEN = re.compile(r"[^A-Za-z0-9_.:/-]")

app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None)


def resolve_line(sim_key: str):
    with psycopg.connect(DATABASE_URL, autocommit=True) as conn:
        row = conn.execute(
            "SELECT line_id FROM lab_sim_lines WHERE sim_key = %s AND is_active",
            (sim_key,),
        ).fetchone()
    return row[0] if row else None


def fetch_upstream(path: str, headers: dict):
    req = urllib.request.Request(f"{UPSTREAM}{path}", headers=headers, method="GET")
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            return r.status, r.read(), r.headers
    except urllib.error.HTTPError as e:
        return e.code, e.read(), e.headers


def _short(value) -> str | None:
    """記録に残す値は識別子だけにする（長さと文字を絞る）。"""
    if value is None:
        return None
    return _SAFE_TOKEN.sub("?", str(value))[:40]


def record_alert(request_id: str, expected_line: str, returned_line, path: str) -> None:
    # 層3：個人情報（氏名・住所・電話番号・請求額など）は入れない。識別子とパスだけを残す
    try:
        with psycopg.connect(DATABASE_URL, autocommit=True) as conn:
            conn.execute(
                "INSERT INTO lab_proxy_alerts (alert_kind, request_id, expected_line_id, returned_line_id, request_path) "
                "VALUES ('identity_mismatch', %s, %s, %s, %s)",
                (request_id, _short(expected_line), _short(returned_line), _short(path)),
            )
    except psycopg.Error as e:
        print(f"ALERT_STORE_FAILED request_id={request_id} sqlstate={e.sqlstate}", flush=True)
    print(
        f"ALERT identity_mismatch request_id={request_id} expected={_short(expected_line)} returned={_short(returned_line)}",
        flush=True,
    )


@app.get("/ready")
def ready():
    upstream_ready = False
    seeded = 0
    try:
        with urllib.request.urlopen(f"{UPSTREAM}/ready", timeout=3) as r:
            d = json.loads(r.read().decode("utf-8"))
            seeded = int(d.get("subscribers_seeded", 0))
            upstream_ready = d.get("service") == "jusnity-line-portal-lab-api"
    except Exception:
        upstream_ready = False
    status = 200 if upstream_ready else 503
    return JSONResponse(
        {"service": SERVICE, "variant": VARIANT, "upstream_ready": upstream_ready, "subscribers_seeded": seeded},
        status_code=status,
        headers=NO_STORE,
    )


@app.get("/api/{path:path}")
def forward(path: str, request: Request):
    sim_key = request.headers.get("x-lab-sim-key", "").strip()
    line_id = resolve_line(sim_key) if sim_key else None
    if not line_id:
        return JSONResponse({"detail": "line_authentication_required"}, status_code=401, headers=NO_STORE)

    # 層1：回線と要求番号はこの要求の中だけの変数。ほかの要求から書き換えられない
    request_id = uuid.uuid4().hex
    time.sleep(HOLD_SECONDS)

    # 層4：中継するヘッダーはプロキシが決めたものだけ。利用者の x-lab-* は重ねない
    upstream_headers = {"x-lab-line-id": line_id, "x-lab-request-id": request_id}

    query = f"?{request.url.query}" if request.url.query else ""
    status, body, headers = fetch_upstream(f"/api/{path}{query}", upstream_headers)
    ctype = headers.get("content-type", "application/json")

    if status == 200:
        # 層2：要求データ（回線・要求番号）と応答データ（誰の情報か・要求番号）を照らし合わせる
        try:
            data = json.loads(body.decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            data = None
        body_subject = data.get("subject_line_id") if isinstance(data, dict) else None
        header_subject = headers.get("x-lab-subject-line")
        echoed_id = headers.get("x-lab-request-id")
        if body_subject != line_id or header_subject != line_id or echoed_id != request_id:
            record_alert(request_id, line_id, body_subject if body_subject != line_id else header_subject, f"/api/{path}")
            return JSONResponse({"detail": "identity_consistency_check_failed"}, status_code=502, headers=NO_STORE)

    return Response(content=body, status_code=status, media_type=ctype, headers=NO_STORE)

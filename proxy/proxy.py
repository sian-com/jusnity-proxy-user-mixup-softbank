"""回線認証のプロキシ（教材用の架空サービス・脆弱性のある構成）。

端末が送る回線の鍵（X-Lab-Sim-Key）から回線を引き、バックエンドへ X-Lab-Line-Id を付けて中継する。
利用者はパスワードを入力しない。バックエンドはこのヘッダーだけで本人を決める。
"""
import json
import os
import time
import urllib.error
import urllib.request
import uuid

import psycopg
from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse, Response

DATABASE_URL = os.environ["PROXY_DATABASE_URL"]
UPSTREAM = os.environ.get("LAB_UPSTREAM", "http://api:8000")
# 回線属性の照会や上流への接続準備にかかる時間を模した待ち（ミリ秒）
HOLD_SECONDS = float(os.environ.get("LAB_PROXY_HOLD_MS", "120")) / 1000.0
SERVICE = "jusnity-line-portal-lab"
VARIANT = "vulnerable-main"
NO_STORE = {"Cache-Control": "no-store"}

app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None)

# 教材用の脆弱性（識別の層）：処理中の回線を、同時に動くすべての要求で共有する入れ物に置いている。
# 要求が1件ずつなら問題は出ないが、同時に多数届くと、あとから来た要求の回線で上書きされる。
_current = {"line_id": None}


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
            return r.status, r.read(), r.headers.get("content-type", "application/json")
    except urllib.error.HTTPError as e:
        return e.code, e.read(), e.headers.get("content-type", "application/json")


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

    _current["line_id"] = line_id
    time.sleep(HOLD_SECONDS)

    request_id = uuid.uuid4().hex
    upstream_headers = {
        "x-lab-line-id": _current["line_id"],
        "x-lab-request-id": request_id,
    }
    # 教材用の脆弱性（構成の層）：利用者側の補助ヘッダー（x-lab-*）を、あとから重ねてそのまま渡している。
    for k, v in request.headers.items():
        if k.lower().startswith("x-lab-") and k.lower() != "x-lab-sim-key":
            upstream_headers[k.lower()] = v

    query = f"?{request.url.query}" if request.url.query else ""
    status, body, ctype = fetch_upstream(f"/api/{path}{query}", upstream_headers)
    # 応答の中身が「この要求の回線の人のもの」かは確かめずにそのまま返す
    return Response(content=body, status_code=status, media_type=ctype, headers=NO_STORE)

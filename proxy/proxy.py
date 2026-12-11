"""回線認証のプロキシ（教材用の架空サービス・多層修正済み）。

端末が送る回線の鍵（X-Lab-Sim-Key）から回線を引き、バックエンドへ X-Lab-Line-Id を付けて中継する。

- 層1（識別）：回線と要求番号は、その要求の処理の中だけの変数に置く（要求をまたいで共有しない）。
- 層2（整合性）：応答の本文（subject_line_id・request_id）とヘッダー（X-Lab-Subject-Line・X-Lab-Request-Id）が、
  要求に付けた回線・要求番号と一致するときだけ中身を返す。違えば 502 で止める。
- 層3（監視）：不一致を見つけたら、個人情報を含めずに lab_proxy_alerts へ記録し、ログに ALERT を出す。
- 層4（構成）：利用者が送った x-lab-* ヘッダーは中継しない（回線の鍵はプロキシの中だけで使う）。
  中継先のパスも許可リスト（/api/me/contract）だけに絞る。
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
ALLOWED_PATHS = frozenset({"me/contract"})
_SAFE_TOKEN = re.compile(r"[^A-Za-z0-9_.:/-]")
_LINE_ID_RE = re.compile(r"^L-\d{4}$")


class _NoRedirectHandler(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


_OPENER = urllib.request.build_opener(_NoRedirectHandler)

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
        with _OPENER.open(req, timeout=10) as r:
            return r.status, r.read(), r.headers
    except urllib.error.HTTPError as e:
        return e.code, e.read(), e.headers
    except (urllib.error.URLError, TimeoutError, OSError):
        return None, b"", {}


def _short(value) -> str | None:
    """記録に残すパスや種別の文字と長さを絞る。"""
    if value is None:
        return None
    return _SAFE_TOKEN.sub("?", str(value))[:40]


def _safe_line_id(value) -> str:
    """回線 ID 形式（L-xxxx）に合わない値は丸め、万一の個人情報混入を防ぐ。"""
    if isinstance(value, str) and _LINE_ID_RE.fullmatch(value):
        return value
    return "<invalid>"


def check_consistency(expected_line: str, request_id: str, body: bytes, headers) -> tuple[bool, str | None, str | None]:
    """応答の本文とヘッダーが要求の回線・要求番号と一致するか検証する。

    戻り値: (一致したか, alert_kind, 記録用の returned_line_id トークン)
    """
    try:
        data = json.loads(body.decode("utf-8"))
    except (ValueError, UnicodeDecodeError):
        data = None
    body_subject = data.get("subject_line_id") if isinstance(data, dict) else None
    body_request_id = data.get("request_id") if isinstance(data, dict) else None
    h = {k.lower(): v for k, v in headers.items()} if headers is not None else {}
    header_subject = h.get("x-lab-subject-line")
    echoed_id = h.get("x-lab-request-id")

    line_mismatch = body_subject != expected_line or header_subject != expected_line
    req_id_mismatch = echoed_id != request_id or body_request_id != request_id

    if line_mismatch:
        raw_returned = body_subject if body_subject != expected_line else header_subject
        return False, "identity_mismatch", _safe_line_id(raw_returned)
    if req_id_mismatch:
        return False, "request_id_mismatch", "<request_id_mismatch>"
    return True, None, None


def record_alert(
    request_id: str,
    expected_line: str,
    returned_line: str,
    path: str,
    alert_kind: str = "identity_mismatch",
) -> None:
    # 層3：個人情報（氏名・住所・電話番号・生年月日・請求額など）は入れない。識別子とパスだけを残す
    kind_token = _short(alert_kind) or "identity_mismatch"
    expected_token = _safe_line_id(expected_line)
    returned_token = (
        returned_line if returned_line in ("<invalid>", "<request_id_mismatch>") else _safe_line_id(returned_line)
    )
    path_token = _short(path)
    try:
        with psycopg.connect(DATABASE_URL, autocommit=True) as conn:
            conn.execute(
                "INSERT INTO lab_proxy_alerts (alert_kind, request_id, expected_line_id, returned_line_id, request_path) "
                "VALUES (%s, %s, %s, %s, %s)",
                (kind_token, request_id, expected_token, returned_token, path_token),
            )
    except psycopg.Error as e:
        print(f"ALERT_STORE_FAILED request_id={request_id} sqlstate={e.sqlstate}", flush=True)
    print(
        f"ALERT {kind_token} request_id={request_id} expected={expected_token} returned={returned_token}",
        flush=True,
    )


@app.get("/ready")
def ready():
    upstream_ready = False
    seeded = 0
    try:
        with _OPENER.open(f"{UPSTREAM}/ready", timeout=3) as r:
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
    # 層4：許可リストにないパスや生パスに余計なエンコード/正規化を含む要求は上流へ中継しない
    raw_path = request.scope.get("raw_path")
    if path not in ALLOWED_PATHS or (raw_path and raw_path != f"/api/{path}".encode("ascii")):
        return JSONResponse({"detail": "not_found"}, status_code=404, headers=NO_STORE)

    sim_key = request.headers.get("x-lab-sim-key", "").strip()
    line_id = resolve_line(sim_key) if sim_key else None
    if not line_id:
        return JSONResponse({"detail": "line_authentication_required"}, status_code=401, headers=NO_STORE)

    # 層1：回線と要求番号はこの要求の中だけの変数。ほかの要求から書き換えられない
    request_id = uuid.uuid4().hex
    time.sleep(HOLD_SECONDS)

    # 層4：中継するヘッダーはプロキシが決めたものだけ。利用者の x-lab-* は重ねない
    upstream_headers = {"x-lab-line-id": line_id, "x-lab-request-id": request_id}
    upstream_path = f"/api/{path}"

    status, body, headers = fetch_upstream(upstream_path, upstream_headers)
    if status is None:
        return JSONResponse({"detail": "upstream_unavailable"}, status_code=502, headers=NO_STORE)
    if 300 <= status < 400:
        return JSONResponse({"detail": "upstream_unexpected_redirect"}, status_code=502, headers=NO_STORE)

    ctype = headers.get("content-type", "application/json")
    if 200 <= status < 300:
        # 層2：要求データ（回線・要求番号）と応答データ（本文とヘッダー）を照らし合わせる
        ok, alert_kind, returned_token = check_consistency(line_id, request_id, body, headers)
        if not ok:
            record_alert(request_id, line_id, returned_token or "<invalid>", upstream_path, alert_kind=alert_kind or "identity_mismatch")
            return JSONResponse({"detail": "identity_consistency_check_failed"}, status_code=502, headers=NO_STORE)

    return Response(content=body, status_code=status, media_type=ctype, headers=NO_STORE)

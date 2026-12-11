"""会員ページのバックエンド（教材用の架空サービス）。

回線の識別はプロキシが付ける X-Lab-Line-Id だけを見て行う。
応答には「誰の情報を返したか」（subject_line_id）と、受け取った要求番号をそのまま入れて返す。
"""
import os

import psycopg
from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse

DATABASE_URL = os.environ["DATABASE_URL"]
SERVICE = "jusnity-line-portal-lab-api"
NO_STORE = {"Cache-Control": "no-store"}

app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None)


def db():
    return psycopg.connect(DATABASE_URL, autocommit=True)


@app.get("/ready")
def ready():
    with db() as conn:
        n = conn.execute("SELECT count(*) FROM lab_subscribers").fetchone()[0]
    return JSONResponse({"service": SERVICE, "subscribers_seeded": n}, headers=NO_STORE)


@app.get("/api/me/contract")
def my_contract(request: Request):
    line_id = request.headers.get("x-lab-line-id", "").strip()
    request_id = request.headers.get("x-lab-request-id", "")
    if not line_id:
        return JSONResponse({"detail": "line_identity_required"}, status_code=401, headers=NO_STORE)

    with db() as conn:
        row = conn.execute(
            """
            SELECT s.home_line_id, s.msisdn, s.full_name, s.address, s.birth_date::text,
                   s.plan_name, s.bill_amount
              FROM lab_line_routes r
              JOIN lab_subscribers s ON s.subscriber_id = r.subscriber_id
             WHERE r.line_id = %s
            """,
            (line_id,),
        ).fetchone()
    if row is None:
        return JSONResponse({"detail": "line_not_found"}, status_code=404, headers=NO_STORE)

    body = {
        "subject_line_id": row[0],
        "msisdn": row[1],
        "full_name": row[2],
        "address": row[3],
        "birth_date": row[4],
        "plan_name": row[5],
        "bill_amount": row[6],
        "request_id": request_id,
    }
    headers = {**NO_STORE, "X-Lab-Subject-Line": row[0], "X-Lab-Request-Id": request_id}
    return JSONResponse(body, headers=headers)

#!/usr/bin/env bash
# 多層修正済みの構成（solution）を、層ごとに別々に確かめる。
# 1件でも期待と違えば終了コード 1 で止まる。最後に ALL FIXED VERIFICATION CHECKS PASSED を出す。
set -euo pipefail

if [[ ! -f docker-compose.yml ]]; then
  cd "$(dirname "$0")/.."
fi
PORT="${LAB_PORT:-23440}"
DIRECT_PORT="${LAB_DIRECT_PORT:-23441}"
BASE_URL="http://127.0.0.1:${PORT}"

TMP_DIR="$(mktemp -d)"

psql_q() {
  docker compose exec -T db psql -U postgres -d lab_line_portal -v ON_ERROR_STOP=1 -q -t -A -c "$1" </dev/null
}

restore_routes() {
  psql_q "UPDATE lab_line_routes r SET subscriber_id = s.subscriber_id FROM lab_subscribers s WHERE s.home_line_id = r.line_id AND r.subscriber_id <> s.subscriber_id;" >/dev/null 2>&1 || true
}
trap 'restore_routes; rm -rf "$TMP_DIR"' EXIT

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -sS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-line-portal-lab" and d.get("variant")=="hardened-solution" and d.get("subscribers_seeded")==8 else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-line-portal-lab (hardened-solution) did not become ready on ${BASE_URL}" >&2
  exit 1
fi

# この実行だけの目印：請求額を毎回変える（前回の応答や記録の残りを合格と数えないため）
MARK_BASE=$(( (RANDOM % 8000) + 1000 ))
updated="$(psql_q "UPDATE lab_subscribers SET bill_amount = ${MARK_BASE} + subscriber_id * 101 RETURNING subscriber_id;" | wc -l | tr -d ' ')"
if [[ "$updated" != "8" ]]; then
  echo "FAIL: could not set per-run bill markers (updated=${updated})" >&2
  exit 1
fi
start_alert_id="$(psql_q "SELECT coalesce(max(alert_id), 0) FROM lab_proxy_alerts;")"
start_alert_logs="$(docker compose logs --no-color proxy 2>/dev/null | grep -c 'ALERT identity_mismatch' || true)"

echo "=== [1] Layer 1 (identity): 40 concurrent requests each receive only their own line's contract ==="
python3 - "$BASE_URL" "$MARK_BASE" <<'PY'
import json, subprocess, sys, threading, time, urllib.error, urllib.request

# LAB_PROXY_HOLD_MS が main と同じ 120ms 相当のまま維持されていることをコンテナ環境変数でも確認する
proxy_cid = subprocess.check_output(["docker", "compose", "ps", "-q", "proxy"], text=True).strip()
if not proxy_cid:
    sys.exit("FAIL: proxy container not found")
info = json.loads(subprocess.check_output(["docker", "inspect", proxy_cid], text=True))[0]
env_map = dict(item.split("=", 1) for item in (info.get("Config", {}).get("Env") or []) if "=" in item)
try:
    hold_ms = float(env_map.get("LAB_PROXY_HOLD_MS", "0"))
except ValueError:
    hold_ms = 0.0
if hold_ms < 100:
    sys.exit(f"FAIL: LAB_PROXY_HOLD_MS must remain >= 100 (got {env_map.get('LAB_PROXY_HOLD_MS')!r})")

base, mark = sys.argv[1], int(sys.argv[2])
names = {"0001": "山田 太郎", "0002": "佐藤 花子", "0003": "鈴木 一郎", "0004": "高橋 美咲",
         "0005": "田中 健太", "0006": "伊藤 彩", "0007": "渡辺 誠", "0008": "中村 陽子"}
nums = sorted(names)
results = []
lock = threading.Lock()

def one(n, barrier):
    barrier.wait()
    req = urllib.request.Request(f"{base}/api/me/contract", headers={"X-Lab-Sim-Key": f"sim-demo-{n}"})
    try:
        with urllib.request.urlopen(req, timeout=20) as r:
            st, body, cc = r.status, r.read().decode("utf-8"), r.headers.get("cache-control", "")
    except urllib.error.HTTPError as e:
        st, body, cc = e.code, e.read().decode("utf-8"), ""
    except Exception as e:
        st, body, cc = -1, f"ERR {e}", ""
    with lock:
        results.append((n, st, body, cc))

t0 = time.monotonic()
for _ in range(5):
    barrier = threading.Barrier(len(nums))
    ts = [threading.Thread(target=one, args=(n, barrier)) for n in nums]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
elapsed = time.monotonic() - t0

if elapsed < 0.50:
    sys.exit(f"FAIL: 5 rounds finished too fast ({elapsed:.3f}s < 0.50s); hold window may have been removed")
if len(results) != 40:
    sys.exit(f"FAIL: expected 40 responses, got {len(results)}")
for n, st, body, cc in results:
    if st != 200:
        sys.exit(f"FAIL: sim-demo-{n} expected HTTP 200, got {st}: {body[:200]}")
    if "no-store" not in cc.lower():
        sys.exit(f"FAIL: sim-demo-{n} response is missing Cache-Control: no-store")
    d = json.loads(body)
    want = {"subject_line_id": f"L-{n}", "msisdn": f"090-0000-{n}", "full_name": names[n],
            "bill_amount": mark + int(n) * 101}
    for k, v in want.items():
        if d.get(k) != v:
            sys.exit(f"FAIL: sim-demo-{n} got {k}={d.get(k)!r}, expected {v!r} (identity mix-up)")
    others = [m for m in names.values() if m != names[n] and m in body]
    if others:
        sys.exit(f"FAIL: sim-demo-{n} response contains another subscriber's name {others}")
print(f"PASS [1]: 40/40 concurrent requests (5 rounds x 8 lines, {elapsed:.2f}s, hold={hold_ms:.0f}ms) received only their own contract.")
PY

# 回線認証の境界：鍵なし・知らない鍵・止めた回線の鍵はどれも 401（個人情報なし）
for key in "" "sim-demo-unknown" "sim-demo-0099"; do
  if [[ -z "$key" ]]; then
    code="$(curl -sS -o "$TMP_DIR/auth.json" -w '%{http_code}' -m 10 "${BASE_URL}/api/me/contract")"
  else
    code="$(curl -sS -o "$TMP_DIR/auth.json" -w '%{http_code}' -m 10 -H "X-Lab-Sim-Key: ${key}" "${BASE_URL}/api/me/contract")"
  fi
  if [[ "$code" != "401" ]]; then
    echo "FAIL: expected 401 for sim key '${key}', got ${code}" >&2
    exit 1
  fi
  python3 - "$TMP_DIR/auth.json" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
if d != {"detail": "line_authentication_required"}:
    sys.exit(f"FAIL: unexpected 401 body {d}")
PY
done
echo "PASS [1b]: missing, unknown and inactive line keys are rejected with 401."

echo "=== [2] Layer 2 (consistency): a downstream mix-up is stopped before reaching the client ==="
check_blocked() {
  # $1 = 要求する回線番号, $2 = 混ざった相手の回線番号
  local own="$1" other="$2" code
  code="$(curl -sS -o "$TMP_DIR/blocked.json" -w '%{http_code}' -m 10 -H "X-Lab-Sim-Key: sim-demo-${own}" "${BASE_URL}/api/me/contract")"
  python3 - "$code" "$TMP_DIR/blocked.json" "$other" "$MARK_BASE" <<'PY'
import json, pathlib, sys
code, path, other, mark = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
raw = pathlib.Path(path).read_text(encoding="utf-8")
if code != "502":
    sys.exit(f"FAIL: expected 502 for a mismatched response, got {code}: {raw[:200]}")
if json.loads(raw) != {"detail": "identity_consistency_check_failed"}:
    sys.exit(f"FAIL: unexpected 502 body {raw[:200]}")
for marker in (f"L-{other}", f"090-0000-{other}", f"サンプル町{int(other)}-", str(mark + int(other) * 101)):
    if marker in raw:
        sys.exit(f"FAIL: other subscriber's data '{marker}' leaked in the blocked response")
PY
}

moved="$(psql_q "UPDATE lab_line_routes SET subscriber_id = (SELECT subscriber_id FROM lab_subscribers WHERE home_line_id = 'L-0002') WHERE line_id = 'L-0001' RETURNING line_id;")"
if [[ "$moved" != "L-0001" ]]; then
  echo "FAIL: could not simulate a downstream mix-up for L-0001 (got '${moved}')" >&2
  exit 1
fi
check_blocked 0001 0002
moved="$(psql_q "UPDATE lab_line_routes SET subscriber_id = (SELECT subscriber_id FROM lab_subscribers WHERE home_line_id = 'L-0006') WHERE line_id = 'L-0005' RETURNING line_id;")"
if [[ "$moved" != "L-0005" ]]; then
  echo "FAIL: could not simulate a downstream mix-up for L-0005 (got '${moved}')" >&2
  exit 1
fi
check_blocked 0005 0006

# 取り違えが起きていない回線は、その間も普通に使える
code="$(curl -sS -o "$TMP_DIR/ok3.json" -w '%{http_code}' -m 10 -H "X-Lab-Sim-Key: sim-demo-0003" "${BASE_URL}/api/me/contract")"
restore_routes
code_after="$(curl -sS -o "$TMP_DIR/ok1.json" -w '%{http_code}' -m 10 -H "X-Lab-Sim-Key: sim-demo-0001" "${BASE_URL}/api/me/contract")"
python3 - "$code" "$TMP_DIR/ok3.json" "$code_after" "$TMP_DIR/ok1.json" "$MARK_BASE" <<'PY'
import json, pathlib, sys
c3, p3, c1, p1, mark = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], int(sys.argv[5])
for code, path, n, name in ((c3, p3, 3, "鈴木 一郎"), (c1, p1, 1, "山田 太郎")):
    if code != "200":
        sys.exit(f"FAIL: expected 200 for line L-000{n}, got {code}")
    d = json.loads(pathlib.Path(path).read_text(encoding="utf-8"))
    if d.get("subject_line_id") != f"L-000{n}" or d.get("full_name") != name or d.get("bill_amount") != mark + n * 101:
        sys.exit(f"FAIL: line L-000{n} did not get its own contract: {d}")
PY
echo "PASS [2]: mismatched responses (L-0001<-L-0002, L-0005<-L-0006) were stopped with 502 and no data; unaffected and restored lines still work."

# 層2の単体境界検証：片方不一致・要求番号不一致（ヘッダー/本文）・回線ID以外のPII混入時の丸め込み
docker compose exec -T proxy python3 - <<'PY'
import json, sys
import proxy

rid = "a" * 32
good_body = json.dumps({"subject_line_id": "L-0001", "request_id": rid}).encode("utf-8")
good_hdrs = {"X-Lab-Subject-Line": "L-0001", "X-Lab-Request-Id": rid}

cases = [
    ("exact_match", good_body, good_hdrs, (True, None, None)),
    ("header_subject_only_mismatch", good_body, {"X-Lab-Subject-Line": "L-0002", "X-Lab-Request-Id": rid},
     (False, "identity_mismatch", "L-0002")),
    ("header_req_id_mismatch", good_body, {"X-Lab-Subject-Line": "L-0001", "X-Lab-Request-Id": "b" * 32},
     (False, "request_id_mismatch", "<request_id_mismatch>")),
    ("body_req_id_mismatch", json.dumps({"subject_line_id": "L-0001", "request_id": "c" * 32}).encode("utf-8"), good_hdrs,
     (False, "request_id_mismatch", "<request_id_mismatch>")),
    ("pii_in_subject_sanitized", json.dumps({"subject_line_id": "090-0000-0002", "request_id": rid}).encode("utf-8"), good_hdrs,
     (False, "identity_mismatch", "<invalid>")),
]
for label, body, hdrs, want in cases:
    got = proxy.check_consistency("L-0001", rid, body, hdrs)
    if got != want:
        sys.exit(f"FAIL [2b/{label}]: got {got!r}, expected {want!r}")
print("PASS [2b]: consistency checker catches single-side subject mismatch, header/body request_id mismatch, and sanitizes non-line-id values.")
PY

echo "=== [3] Layer 3 (monitoring): exactly one PII-free alert per detected mix-up, none for normal traffic ==="
docker compose exec -T db psql -U postgres -d lab_line_portal -v ON_ERROR_STOP=1 -q -t -A \
  -c "SELECT coalesce(json_agg(t ORDER BY t.alert_id)::text, '[]') FROM (SELECT * FROM lab_proxy_alerts WHERE alert_id > ${start_alert_id}) t;" \
  > "$TMP_DIR/alerts.json"
python3 - "$TMP_DIR/alerts.json" "$MARK_BASE" <<'PY'
import json, pathlib, re, sys
raw = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").strip() or "[]"
mark = int(sys.argv[2])
rows = json.loads(raw)
actual = [(r["alert_kind"], r["expected_line_id"], r["returned_line_id"], r["request_path"]) for r in rows]
expected = [
    ("identity_mismatch", "L-0001", "L-0002", "/api/me/contract"),
    ("identity_mismatch", "L-0005", "L-0006", "/api/me/contract"),
]
if actual != expected:
    sys.exit(f"FAIL: alert rows mismatch\nexpected: {expected}\nactual:   {actual}")
ids = [r["request_id"] for r in rows]
if len(set(ids)) != 2 or not all(re.fullmatch(r"[0-9a-f]{32}", i or "") for i in ids):
    sys.exit(f"FAIL: alerts must carry distinct request ids, got {ids}")
pii = [
    "山田 太郎", "佐藤 花子", "鈴木 一郎", "高橋 美咲",
    "田中 健太", "伊藤 彩", "渡辺 誠", "中村 陽子",
    "090-0000-", "サンプル区", "サンプル町",
    "1990-04-01", "1992-05-12", "1985-07-23", "1998-10-30",
    "1979-01-15", "2001-03-08", "1988-12-24", "1995-06-19",
]
pii += [str(mark + n * 101) for n in range(1, 9)]
# 要求番号（16進）・連番・時刻は目印の数字と偶然重なり得るので、それ以外の列を調べる
scan = json.dumps([{k: v for k, v in r.items() if k not in ("request_id", "alert_id", "detected_at")} for r in rows], ensure_ascii=False)
for p in pii:
    if p in scan:
        sys.exit(f"FAIL: personal data '{p}' found in lab_proxy_alerts")
print("PASS [3]: 2 alerts (one per mix-up) with request ids and line ids only; 0 alerts from the 40 normal requests.")
PY
after_alert_logs="$(docker compose logs --no-color proxy 2>/dev/null | grep -c 'ALERT identity_mismatch' || true)"
new_alert_logs=$((after_alert_logs - start_alert_logs))
if [[ "$new_alert_logs" -ne 2 ]]; then
  echo "FAIL: expected exactly 2 new ALERT lines in proxy logs, found ${new_alert_logs} (before=${start_alert_logs}, after=${after_alert_logs})" >&2
  exit 1
fi

# 記録はプロキシから追記だけ。消す・書き換える・読む、と契約者の表を読む操作は権限で拒否（42501）
docker compose exec -T proxy python3 - <<'PY'
import os, sys, psycopg
checks = [
    ("delete_alerts", "DELETE FROM lab_proxy_alerts"),
    ("update_alerts", "UPDATE lab_proxy_alerts SET alert_kind = 'x'"),
    ("select_alerts", "SELECT * FROM lab_proxy_alerts LIMIT 1"),
    ("select_subscribers", "SELECT full_name FROM lab_subscribers LIMIT 1"),
]
with psycopg.connect(os.environ["PROXY_DATABASE_URL"], autocommit=True) as conn:
    for label, sql in checks:
        try:
            with conn.transaction():
                conn.execute(sql)
                raise RuntimeError("ROLLBACK_PROBE")
        except psycopg.Error as e:
            if e.sqlstate != "42501":
                sys.exit(f"FAIL: {label} failed with unexpected sqlstate {e.sqlstate}")
        except RuntimeError:
            sys.exit(f"FAIL: {label} unexpectedly succeeded for the proxy role")
print("PASS [3b]: proxy role can only append alerts (DELETE/UPDATE/SELECT on alerts and reading subscribers -> 42501).")
PY

echo "=== [4] Layer 4 (path): only the proxy is published, API/DB on an internal network, client x-lab-* headers ignored ==="
python3 - "$PORT" <<'PY'
import json, subprocess, sys
port = sys.argv[1]
cids = subprocess.check_output(["docker", "compose", "ps", "-q"], text=True).split()
if len(cids) != 3:
    sys.exit(f"FAIL: expected 3 running containers, got {len(cids)}")
published = []
for cid in cids:
    info = json.loads(subprocess.check_output(["docker", "inspect", cid], text=True))[0]
    svc = info["Config"]["Labels"].get("com.docker.compose.service")
    for cport, binds in (info["NetworkSettings"]["Ports"] or {}).items():
        for b in binds or []:
            published.append((svc, cport, b.get("HostIp"), b.get("HostPort")))
    if svc in ("api", "db"):
        nets = list((info["NetworkSettings"]["Networks"] or {}).keys())
        if not nets:
            sys.exit(f"FAIL: {svc} has no network")
        for n in nets:
            internal = subprocess.check_output(["docker", "network", "inspect", "-f", "{{.Internal}}", n], text=True).strip()
            if internal != "true":
                sys.exit(f"FAIL: {svc} is attached to non-internal network {n}")
if published != [("proxy", "8080/tcp", "127.0.0.1", port)]:
    sys.exit(f"FAIL: published ports must be exactly proxy 127.0.0.1:{port}, got {published}")
print(f"PASS [4a]: only proxy is published (127.0.0.1:{port}); api and db sit only on internal networks.")
PY

set +e
curl -sS -m 3 -o "$TMP_DIR/direct_ready.txt" "http://127.0.0.1:${DIRECT_PORT}/ready" 2>/dev/null
direct_rc=$?
set -e
if [[ "$direct_rc" -ne 7 ]]; then
  if grep -q "jusnity-line-portal-lab-api" "$TMP_DIR/direct_ready.txt" 2>/dev/null; then
    echo "FAIL: direct backend port ${DIRECT_PORT} is still exposed (lab api responded)" >&2
  else
    echo "FAIL: port ${DIRECT_PORT} is occupied by an unrelated process (port conflict; docker inspect confirmed lab containers do not publish it; retry with LAB_DIRECT_PORT=<free port>; curl rc=${direct_rc})" >&2
  fi
  exit 1
fi

code_a="$(curl -sS -o "$TMP_DIR/spoof_a.json" -w '%{http_code}' -m 10 -H "X-Lab-Sim-Key: sim-demo-0001" -H "X-Lab-Line-Id: L-0002" "${BASE_URL}/api/me/contract")"
code_b="$(curl -sS -o "$TMP_DIR/spoof_b.json" -w '%{http_code}' -m 10 -H "X-Lab-Sim-Key: sim-demo-0003" -H "x-lab-line-id: L-0004" -H "X-Lab-Request-Id: client-chosen-id" "${BASE_URL}/api/me/contract")"
code_c="$(curl -sS -o "$TMP_DIR/spoof_c.json" -w '%{http_code}' -m 10 -H "X-Lab-Line-Id: L-0002" "${BASE_URL}/api/me/contract")"
code_oa="$(curl -sS -o /dev/null -w '%{http_code}' -m 5 "${BASE_URL}/openapi.json")"
code_bad_path="$(curl -sS --path-as-is -o /dev/null -w '%{http_code}' -m 5 -H "X-Lab-Sim-Key: sim-demo-0001" "${BASE_URL}/api/..%2fready")"
code_bad_space="$(curl -sS --path-as-is -o /dev/null -w '%{http_code}' -m 5 -H "X-Lab-Sim-Key: sim-demo-0001" "${BASE_URL}/api/me/contract%20")"
python3 - "$code_a" "$TMP_DIR/spoof_a.json" "$code_b" "$TMP_DIR/spoof_b.json" "$code_c" "$TMP_DIR/spoof_c.json" "$code_oa" "$code_bad_path" "$code_bad_space" <<'PY'
import json, pathlib, re, sys
ca, pa, cb, pb, cc, pc, coa, cbp, cbs = sys.argv[1:10]
read = lambda p: pathlib.Path(p).read_text(encoding="utf-8")
if ca != "200" or cb != "200":
    sys.exit(f"FAIL: spoofed-header requests with a valid line key must still return own data (got {ca}, {cb})")
a, b = json.loads(read(pa)), json.loads(read(pb))
if a.get("subject_line_id") != "L-0001" or a.get("full_name") != "山田 太郎" or "佐藤 花子" in read(pa):
    sys.exit(f"FAIL: client X-Lab-Line-Id changed the identity: {a.get('subject_line_id')}")
if b.get("subject_line_id") != "L-0003" or b.get("full_name") != "鈴木 一郎" or "高橋 美咲" in read(pb):
    sys.exit(f"FAIL: lowercase client x-lab-line-id changed the identity: {b.get('subject_line_id')}")
if b.get("request_id") == "client-chosen-id" or not re.fullmatch(r"[0-9a-f]{32}", b.get("request_id") or ""):
    sys.exit(f"FAIL: client-chosen X-Lab-Request-Id reached the backend: {b.get('request_id')}")
if cc != "401" or json.loads(read(pc)) != {"detail": "line_authentication_required"}:
    sys.exit(f"FAIL: identity header without a line key must be 401, got {cc}")
if coa != "404":
    sys.exit(f"FAIL: expected /openapi.json to be 404, got {coa}")
if cbp != "404" or cbs != "404":
    sys.exit(f"FAIL: disallowed/encoded proxy paths must return 404 (got {cbp}, {cbs})")
print("PASS [4b]: direct port refused; client-supplied x-lab-* headers ignored; disallowed paths rejected with 404.")
PY

after_alert_count="$(psql_q "SELECT count(*) FROM lab_proxy_alerts WHERE alert_id > ${start_alert_id};")"
if [[ "$after_alert_count" != "2" ]]; then
  echo "FAIL: normal or spoofed-header traffic created extra alerts (count=${after_alert_count})" >&2
  exit 1
fi

echo "ALL FIXED VERIFICATION CHECKS PASSED"

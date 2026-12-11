#!/usr/bin/env bash
# solution（4層を直した構成）を層ごとに別々に確かめる。どの層の修正を戻しても、その層の確認で落ちる。
# 1件でも期待と違えば終了コード 1 で止まる。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-21420}"
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE_ID="jusnity-trip-booking-lab"
# docker-compose.yml の app に渡している演習用の暗号鍵（DB には保存しない）
FIELD_KEY="demo_field_key_change_me"

TMP_DIR="$(mktemp -d)"
LINK_VERIFY_INSERTED=0
cleanup() {
  if [[ "$LINK_VERIFY_INSERTED" -eq 1 ]]; then
    psql_db "DELETE FROM link_clients WHERE client_id LIKE 'lab_link_verify_%_${RUN_ID}';" >/dev/null 2>&1 || true
    LINK_VERIFY_INSERTED=0
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# 実行のたびに変わる目印
RUN_ID="$(python3 -c 'import secrets; print(secrets.token_hex(4))')"
ACCOUNT_MARK="$(python3 -c 'import secrets; print("8" + "".join(secrets.choice("0123456789") for _ in range(6)))')"
MARK_LAST4="${ACCOUNT_MARK#???}"

# http_req METHOD PATH OUTFILE [AUTH_HEADER_VALUE] [JSON_BODY] -> HTTP 状態を標準出力へ（接続できなければ 000）
http_req() {
  if [[ $# -lt 3 ]]; then
    echo "INTERNAL ERROR: http_req needs at least 3 args, got $#" >&2
    exit 1
  fi
  local method="$1" path="$2" out="$3" auth="${4:-}" body="${5:-}"
  local args=(-sS --noproxy '*' -m 5 --path-as-is -o "$out" -w '%{http_code}' -X "$method")
  if [[ -n "$auth" ]]; then
    args+=(-H "Authorization: ${auth}")
  fi
  if [[ -n "$body" ]]; then
    args+=(-H "Content-Type: application/json" --data "$body")
  fi
  curl "${args[@]}" "${BASE_URL}${path}" 2>/dev/null || true
}

psql_db() {
  docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d lab_booking -t -A -q -c "$1"
}

echo "=== [0] Waiting for ${SERVICE_ID} hardened-solution (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS --noproxy '*' -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if echo "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-trip-booking-lab" and d.get("variant")=="hardened-solution" else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: ${SERVICE_ID} (hardened-solution) did not become ready on ${BASE_URL}" >&2
  exit 1
fi

echo "=== [1] Layer 1 (code): completion page requires login and booking ownership ==="
body="{\"route_name\":\"サンプル駅前 → サンプル空港\",\"depart_at\":\"2026-10-01 08:00\",\"passenger_name\":\"検証 ${RUN_ID}\",\"passenger_phone\":\"090-0000-0088\",\"passenger_email\":\"verify@example.invalid\",\"seat_count\":1}"
st="$(http_req POST /api/bus/bookings "$TMP_DIR/create.json" "Bearer tok_member_yamada" "$body")"
if [[ "$st" != "201" ]]; then
  echo "FAIL: owner could not create a booking (HTTP ${st})" >&2
  exit 1
fi
python3 - "$TMP_DIR/create.json" > "$TMP_DIR/new_code.txt" <<'PY'
import json, re, sys
code = json.load(open(sys.argv[1], encoding="utf-8")).get("booking_code", "")
if not re.fullmatch(r"BUS-[0-9A-F]{12}", code):
    sys.exit(f"FAIL: new booking code is not the random form BUS-<12 hex>: {code!r}")
print(code)
PY
new_code="$(cat "$TMP_DIR/new_code.txt")"

# 正常系：持ち主は 200 で見られ、no-store が付く
st="$(curl -sS --noproxy '*' -m 5 -D "$TMP_DIR/own_hdr.txt" -o "$TMP_DIR/own.html" -w '%{http_code}' -H "Authorization: Bearer tok_member_yamada" "${BASE_URL}/bus/complete/${new_code}" 2>/dev/null || true)"
st_seed="$(http_req GET /bus/complete/BUS-260802 "$TMP_DIR/own_seed.html" "Bearer tok_member_sato")"
python3 - "$TMP_DIR" "$st" "$st_seed" "$RUN_ID" <<'PY'
import pathlib, sys
d = pathlib.Path(sys.argv[1]); st, st_seed, run_id = sys.argv[2:5]
if st != "200" or f"検証 {run_id}" not in (d / "own.html").read_text(encoding="utf-8"):
    sys.exit(f"FAIL: owner could not open own completion page (HTTP {st})")
if "cache-control: no-store" not in (d / "own_hdr.txt").read_text(encoding="utf-8").lower():
    sys.exit("FAIL: completion page lacks Cache-Control: no-store")
if st_seed != "200" or "佐藤 花子" not in (d / "own_seed.html").read_text(encoding="utf-8"):
    sys.exit(f"FAIL: seeded owner could not open BUS-260802 (HTTP {st_seed})")
print("PASS [1a]: owners can open their completion pages (new + seeded) with no-store.")
PY

# 拒否：未ログイン・形式違い・不正トークンは 401、他人の予約と存在しない予約は同じ 404
deny_case() {
  local auth="$1" path="$2" want="$3" detail="$4"
  local st
  st="$(http_req GET "$path" "$TMP_DIR/deny.json" "$auth")"
  if [[ "$st" != "$want" ]]; then
    echo "FAIL: expected ${want} for '${auth:-<none>}' ${path}, got ${st}" >&2
    exit 1
  fi
  python3 - "$TMP_DIR/deny.json" "$detail" "$RUN_ID" <<'PY'
import json, sys
raw = open(sys.argv[1], encoding="utf-8").read()
for pii in (sys.argv[3], "山田 太郎", "佐藤 花子", "鈴木 一郎", "090-0000-00", "@example.invalid"):
    if pii in raw:
        sys.exit(f"FAIL: denied response leaked '{pii}'")
if json.loads(raw) != {"detail": sys.argv[2]}:
    sys.exit(f"FAIL: unexpected error body {raw[:200]}")
PY
}
deny_case "" "/bus/complete/${new_code}" 401 authentication_required
deny_case "Basic dG9rX21lbWJlcl95YW1hZGE6" "/bus/complete/${new_code}" 401 authentication_required
deny_case "Bearer invalid_token_xyz" "/bus/complete/${new_code}" 401 authentication_required
deny_case "Bearer " "/bus/complete/${new_code}" 401 authentication_required
deny_case "Bearer tok_member_sato" "/bus/complete/${new_code}" 404 booking_not_found
deny_case "Bearer tok_member_suzuki" "/bus/complete/BUS-260801" 404 booking_not_found
deny_case "Bearer tok_member_yamada" "/bus/complete/BUS-999999" 404 booking_not_found
deny_case "Bearer tok_member_yamada" "/bus/complete/BUS-260802" 404 booking_not_found
for n in 260801 260802 260803 260804 260805 260806; do
  deny_case "" "/bus/complete/BUS-${n}" 401 authentication_required
done
echo "PASS [1b]: 14 denial cases (no login, wrong scheme, bad token, non-owner, unknown code, sequential walk) returned 401/404 without PII."

echo "=== [2] Layer 2 (config): link function is not reachable from outside, retired permissions are refused ==="
for p in "/internal/link/reservations" "//internal/link/reservations" "/%69nternal/link/reservations" "/bus/../internal/link/reservations"; do
  for cred in "lab_link_settlement:demo_link_key_settlement" "lab_link_legacy_2024:demo_link_key_legacy"; do
    cid="${cred%%:*}"
    ckey="${cred#*:}"
    st="$(curl -sS --noproxy '*' -m 5 --path-as-is -o "$TMP_DIR/ext.out" -w '%{http_code}' -H "X-Link-Client: ${cid}" -H "X-Link-Key: ${ckey}" "${BASE_URL}${p}" 2>/dev/null || true)"
    if [[ "$st" != "404" ]]; then
      echo "FAIL: expected 404 from gateway for ${p} (${cid}), got ${st}" >&2
      exit 1
    fi
    if grep -q "TZ00000" "$TMP_DIR/ext.out"; then
      echo "FAIL: passport data leaked through gateway for ${p}" >&2
      exit 1
    fi
  done
done
for p in "/openapi.json" "/docs" "/redoc"; do
  st="$(http_req GET "$p" "$TMP_DIR/doc.out")"
  if [[ "$st" != "404" ]]; then
    echo "FAIL: expected 404 for ${p}, got ${st}" >&2
    exit 1
  fi
done
echo "PASS [2a]: 8 external calls (4 path forms x 2 clients) and 3 docs paths returned 404 at the gateway."

expired_db="$(psql_db "SELECT count(*) FROM link_clients WHERE enabled AND retire_by < current_date;")"
if [[ "$expired_db" != "0" ]]; then
  echo "FAIL: link_clients still has ${expired_db} enabled permission(s) past retire_by" >&2
  exit 1
fi

# 境界：期限が前日の許可は拒否、当日の許可は通る（検証用の行を一時的に足して、確かめたら消す）
LINK_VERIFY_INSERTED=1
psql_db "INSERT INTO link_clients VALUES
  ('lab_link_verify_y_${RUN_ID}', encode(digest('demo_link_key_verify_${RUN_ID}', 'sha256'), 'hex'), 'verify', current_date - 1, TRUE),
  ('lab_link_verify_t_${RUN_ID}', encode(digest('demo_link_key_verify_${RUN_ID}', 'sha256'), 'hex'), 'verify', current_date, TRUE);" >/dev/null
set +e
docker compose exec -T -e RUN_ID="$RUN_ID" app python3 - <<'PY'
import json, os, sys, urllib.error, urllib.request

run_id = os.environ["RUN_ID"]
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

def call(client, key):
    req = urllib.request.Request("http://127.0.0.1:8000/internal/link/reservations")
    if client is not None:
        req.add_header("X-Link-Client", client)
    if key is not None:
        req.add_header("X-Link-Key", key)
    try:
        with opener.open(req, timeout=5) as r:
            return r.status, r.read().decode("utf-8"), r.headers.get("Cache-Control", "")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8"), e.headers.get("Cache-Control", "")

cases = [
    ("current settlement", "lab_link_settlement", "demo_link_key_settlement", 200, None),
    ("retired legacy", "lab_link_legacy_2024", "demo_link_key_legacy", 403, "link_client_not_allowed"),
    ("legacy id + current key", "lab_link_legacy_2024", "demo_link_key_settlement", 403, "link_client_not_allowed"),
    ("current id + wrong key", "lab_link_settlement", "demo_link_key_legacy", 403, "link_client_not_allowed"),
    ("no credentials", None, None, 401, "link_credentials_required"),
    ("expired yesterday", f"lab_link_verify_y_{run_id}", f"demo_link_key_verify_{run_id}", 403, "link_client_not_allowed"),
    ("retire_by today", f"lab_link_verify_t_{run_id}", f"demo_link_key_verify_{run_id}", 200, None),
]
for label, client, key, want, detail in cases:
    st, body, cc = call(client, key)
    if st != want:
        sys.exit(f"FAIL: internal call '{label}' expected {want}, got {st}")
    if want == 200:
        if "no-store" not in cc.lower():
            sys.exit(f"FAIL: internal call '{label}' lacks Cache-Control: no-store ({cc!r})")
        rows = json.loads(body).get("reservations") or []
        if sorted(r.get("passport_no") for r in rows) != ["TZ0000011", "TZ0000022", "TZ0000033"]:
            sys.exit(f"FAIL: internal call '{label}' did not return the 3 reservations")
    else:
        if "TZ00000" in body or json.loads(body) != {"detail": detail}:
            sys.exit(f"FAIL: internal call '{label}' unexpected body {body[:200]}")
print(f"PASS [2b]: {len(cases)} internal calls matched (current=200/no-store, retired/wrong=403, none=401, retire_by boundary yesterday=403 / today=200).")
PY
rc=$?
set -e
psql_db "DELETE FROM link_clients WHERE client_id LIKE 'lab_link_verify_%_${RUN_ID}';" >/dev/null
LINK_VERIFY_INSERTED=0
if [[ "$rc" -ne 0 ]]; then
  exit 1
fi

echo "=== [3] Layer 3 (privilege): report credential reads only the count view ==="
docker compose exec -T app python3 - <<'PY'
import sys
import psycopg

dsn = "postgresql://lab_report_svc:demo_report_pass@db:5432/lab_booking"
with psycopg.connect(dsn, autocommit=True) as conn:
    sup, read_all = conn.execute(
        "SELECT rolsuper, pg_has_role(current_user, 'pg_read_all_data', 'MEMBER') FROM pg_roles WHERE rolname = current_user"
    ).fetchone()
    if sup is not False or read_all is not False:
        sys.exit(f"FAIL: report role superuser={sup} pg_read_all_data={read_all}")

    rows = conn.execute("SELECT product, bookings FROM report_booking_counts ORDER BY product").fetchall()
    if [r[0] for r in rows] != ["air", "bus"] or rows[0][1] < 3 or rows[1][1] < 6:
        sys.exit(f"FAIL: report view returned unexpected rows {rows}")

    readable = conn.execute(
        """
        SELECT n.nspname || '.' || c.relname
        FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE c.relkind IN ('r', 'p', 'm', 'f')
          AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname NOT LIKE 'pg_toast%'
          AND has_schema_privilege(n.oid, 'USAGE') AND has_any_column_privilege(c.oid, 'SELECT')
        """
    ).fetchall()
    if readable:
        sys.exit(f"FAIL: report role can still read base tables: {[r[0] for r in readable]}")

    def sqlstate(sql):
        try:
            conn.execute(sql)
            return "OK"
        except psycopg.Error as e:
            return e.sqlstate

    for t in ("lab_members", "bus_bookings", "air_reservations", "refund_accounts", "link_clients", "lab_app_settings"):
        got = sqlstate(f"SELECT * FROM {t} LIMIT 1")
        if got != "42501":
            sys.exit(f"FAIL: SELECT on {t} expected 42501, got {got}")
    for t in ("lab_backup.refund_accounts_2022", "legacy_fee_logs"):
        got = sqlstate(f"SELECT * FROM {t} LIMIT 1")
        if got not in ("42501", "42P01", "3F000"):
            sys.exit(f"FAIL: SELECT on {t} expected denied/absent, got {got}")
    got = sqlstate("CREATE TABLE public.report_scratch (x int)")
    if got != "42501":
        sys.exit(f"FAIL: CREATE TABLE by report role expected 42501, got {got}")
print("PASS [3]: report role is not superuser, reads the count view only; 6 tables 42501, backup/legacy denied or absent, CREATE 42501.")
PY

echo "=== [4] Layer 4 (data): no leftover log/copy/key, account numbers encrypted with an out-of-DB key ==="
body="{\"bank_code\":\"0001\",\"branch_code\":\"001\",\"account_number\":\"${ACCOUNT_MARK}\",\"holder_kana\":\"ヤマダ タロウ\"}"
st="$(http_req POST /api/refund-accounts "$TMP_DIR/refund.json" "Bearer tok_member_yamada" "$body")"
st_me="$(http_req GET /api/refund-accounts/me "$TMP_DIR/refund_me.json" "Bearer tok_member_yamada")"
st_anon="$(http_req GET /api/refund-accounts/me "$TMP_DIR/refund_anon.json" "")"
python3 - "$TMP_DIR" "$st" "$st_me" "$st_anon" "$ACCOUNT_MARK" <<'PY'
import json, pathlib, sys
d = pathlib.Path(sys.argv[1]); st, st_me, st_anon, mark = sys.argv[2:6]
if st != "201" or json.loads((d / "refund.json").read_text(encoding="utf-8")).get("account_last4") != mark[-4:]:
    sys.exit(f"FAIL: refund account registration failed (HTTP {st})")
me_raw = (d / "refund_me.json").read_text(encoding="utf-8")
last4s = [a.get("account_last4") for a in json.loads(me_raw).get("accounts", [])]
if st_me != "200" or "0011" not in last4s or mark[-4:] not in last4s or mark in me_raw:
    sys.exit(f"FAIL: own refund accounts view broken (HTTP {st_me}, last4={last4s})")
if st_anon != "401":
    sys.exit(f"FAIL: refund accounts without login expected 401, got {st_anon}")
print("PASS [4a]: registration and own last-4 view work; full number is not returned; no login is 401.")
PY

docker compose exec -T db pg_dump -U postgres -d lab_booking --data-only > "$TMP_DIR/dump.sql"
python3 - "$TMP_DIR/dump.sql" "$ACCOUNT_MARK" "$FIELD_KEY" <<'PY'
import pathlib, sys
dump = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
mark, field_key = sys.argv[2], sys.argv[3]
if "COPY public.refund_accounts" not in dump or "COPY public.bus_bookings" not in dump:
    sys.exit("FAIL: pg_dump output does not look like this lab's data")
for needle, label in (
    (mark, "account number registered in this run"),
    ("9990011", "seeded account number 1"),
    ("9990022", "seeded account number 2"),
    ("9990033", "seeded account number 3"),
    ("LFL-2018-", "leftover fee log"),
    ("demo_legacy_cipher_key", "legacy cipher key"),
    (field_key, "field encryption key"),
    ("4111111111111111", "legacy card number"),
    ("refund_accounts_2022", "backup copy"),
):
    if needle in dump:
        sys.exit(f"FAIL: {label} found in the database dump")
print("PASS [4b]: DB dump has no plaintext account numbers, leftover log, backup copy, or keys.")
PY

absent="$(psql_db "SELECT (to_regclass('public.legacy_fee_logs') IS NULL)::text || ',' || ((SELECT count(*) FROM pg_namespace WHERE nspname = 'lab_backup') = 0)::text || ',' || (to_regclass('public.bus_booking_no_seq') IS NULL)::text;")"
if [[ "$absent" != "true,true,true" ]]; then
  echo "FAIL: legacy_fee_logs / lab_backup / bus_booking_no_seq still exist (${absent})" >&2
  exit 1
fi
# db コンテナにマウントされた初期化 SQL に暗号鍵や平文の初期口座番号が存在しないことを確認
docker compose exec -T db cat /docker-entrypoint-initdb.d/01_init.sql > "$TMP_DIR/db_init.sql"
python3 - "$TMP_DIR/db_init.sql" "$FIELD_KEY" <<'PY'
import pathlib, sys
init_sql = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
field_key = sys.argv[2]
for needle, label in (
    (field_key, "field encryption key"),
    ("9990011", "seeded account number 1"),
    ("9990022", "seeded account number 2"),
    ("9990033", "seeded account number 3"),
):
    if needle in init_sql:
        sys.exit(f"FAIL: {label} found in db container init.sql")
PY
# app コンテナ内（DB の外）の鍵で初期データと新規登録口座が復号できることを確認
docker compose exec -T -e ACCOUNT_MARK="$ACCOUNT_MARK" -e MARK_LAST4="$MARK_LAST4" app python3 - <<'PY'
import os, sys
import psycopg
from main import decrypt_field

mark = os.environ["ACCOUNT_MARK"]
last4 = os.environ["MARK_LAST4"]
with psycopg.connect(os.environ["DATABASE_URL"]) as conn:
    rows = conn.execute(
        "SELECT refund_id, account_number_enc FROM refund_accounts WHERE refund_id <= 3 OR account_last4 = %s ORDER BY refund_id",
        (last4,),
    ).fetchall()
plain = [decrypt_field(r[1]) for r in rows]
if plain[:3] != ["9990011", "9990022", "9990033"]:
    sys.exit(f"FAIL: decrypting seeded accounts in app failed ({plain[:3]})")
if mark not in plain:
    sys.exit(f"FAIL: decrypting new account in app failed ({plain})")
PY
echo "PASS [4c]: legacy log/backup/seq are gone; db init.sql has no key/plaintext; app-layer key decrypts seeded and new account numbers."

echo "ALL FIXED VERIFICATION CHECKS PASSED"

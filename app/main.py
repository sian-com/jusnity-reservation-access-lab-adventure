"""教材用の架空の旅行予約サイト（4層を直した構成）。実在のサービスとは関係ありません。"""
import hashlib
import html
import os
import secrets
from typing import Optional

import psycopg
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from fastapi import FastAPI, Header, HTTPException
from fastapi.responses import HTMLResponse, JSONResponse
from psycopg.rows import dict_row
from pydantic import BaseModel, Field

DATABASE_URL = os.environ["DATABASE_URL"]
# 層4：口座番号の暗号鍵は DB の外（このコンテナの環境変数）にだけ置き、暗号化もアプリ層で完結させる
FIELD_KEY = os.environ["LAB_FIELD_KEY"]
FIELD_AES_KEY = hashlib.sha256(FIELD_KEY.encode("utf-8")).digest()
SERVICE_ID = "jusnity-trip-booking-lab"
# 層2（多層防御）：本番想定では OpenAPI / Swagger UI を外部公開しない
app = FastAPI(
    title="Demo Trip Booking Portal",
    openapi_url=None,
    docs_url=None,
    redoc_url=None,
)


class BookingIn(BaseModel):
    route_name: str = Field(min_length=1, max_length=60)
    depart_at: str = Field(pattern=r"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}$")
    passenger_name: str = Field(min_length=1, max_length=40)
    passenger_phone: str = Field(pattern=r"^\d{2,4}-\d{2,4}-\d{3,4}$")
    passenger_email: str = Field(min_length=3, max_length=80)
    seat_count: int = Field(default=1, ge=1, le=9)


class RefundAccountIn(BaseModel):
    bank_code: str = Field(pattern=r"^\d{4}$")
    branch_code: str = Field(pattern=r"^\d{3}$")
    account_number: str = Field(pattern=r"^\d{7}$")
    holder_kana: str = Field(min_length=1, max_length=40)


def get_conn() -> psycopg.Connection:
    return psycopg.connect(DATABASE_URL, row_factory=dict_row)


def sha256_hex(value: str) -> str:
    return hashlib.sha256(value.encode("utf-8")).hexdigest()


def encrypt_field(plaintext: str) -> bytes:
    """アプリ層で AES-256-GCM 暗号化する（DB 側へ鍵も平文も送らない）。"""
    nonce = secrets.token_bytes(12)
    return nonce + AESGCM(FIELD_AES_KEY).encrypt(nonce, plaintext.encode("utf-8"), None)


def decrypt_field(blob: bytes) -> str:
    """アプリ層で AES-256-GCM 復号する。"""
    raw = bytes(blob)
    return AESGCM(FIELD_AES_KEY).decrypt(raw[:12], raw[12:], None).decode("utf-8")


def authenticate(conn: psycopg.Connection, authorization: Optional[str]) -> Optional[dict]:
    if not authorization or not authorization.startswith("Bearer "):
        return None
    token = authorization.removeprefix("Bearer ").strip()
    if not token or len(token) > 128:
        return None
    with conn.cursor() as cur:
        cur.execute(
            "SELECT member_id, display_name FROM lab_members WHERE token_sha256 = %s",
            (sha256_hex(token),),
        )
        return cur.fetchone()


def require_member(conn: psycopg.Connection, authorization: Optional[str]) -> dict:
    member = authenticate(conn, authorization)
    if member is None:
        raise HTTPException(status_code=401, detail="authentication_required")
    return member


@app.get("/ready")
def ready():
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT count(*) AS cnt FROM lab_members")
        members = cur.fetchone()["cnt"]
    return {"status": "ok", "service": SERVICE_ID, "variant": "hardened-solution", "members": members}


@app.post("/api/bus/bookings", status_code=201)
def create_bus_booking(payload: BookingIn, authorization: Optional[str] = Header(default=None)):
    with get_conn() as conn:
        member = require_member(conn, authorization)
        with conn.cursor() as cur:
            # 教材用に足した関連対策：新しい予約番号は連番ではなく推測しにくい値にする
            new_code = "BUS-" + secrets.token_hex(6).upper()
            cur.execute(
                """
                INSERT INTO bus_bookings (booking_code, member_id, route_name, depart_at, passenger_name, passenger_phone, passenger_email, seat_count)
                VALUES (%s, %s, %s, %s, %s, %s, %s, %s)
                RETURNING booking_code
                """,
                (new_code, member["member_id"], payload.route_name, payload.depart_at, payload.passenger_name,
                 payload.passenger_phone, payload.passenger_email, payload.seat_count),
            )
            code = cur.fetchone()["booking_code"]
        conn.commit()
    return {"booking_code": code}


@app.get("/bus/complete/{booking_code}", response_class=HTMLResponse)
def bus_booking_complete(booking_code: str, authorization: Optional[str] = Header(default=None)):
    # 層1：ログインを求め（401）、予約の持ち主でなければ存在しない予約と同じ 404 を返す
    with get_conn() as conn:
        member = require_member(conn, authorization)
        with conn.cursor() as cur:
            cur.execute(
                """
                SELECT booking_code, route_name, depart_at, passenger_name, passenger_phone, passenger_email, seat_count
                FROM bus_bookings WHERE booking_code = %s AND member_id = %s
                """,
                (booking_code, member["member_id"]),
            )
            b = cur.fetchone()
    if b is None:
        raise HTTPException(status_code=404, detail="booking_not_found")
    body = (
        "<!doctype html><html lang='ja'><head><meta charset='utf-8'><title>予約完了（デモ）</title></head><body>"
        "<h1>バスのご予約が完了しました</h1><dl>"
        f"<dt>予約番号</dt><dd id='booking-code'>{html.escape(b['booking_code'])}</dd>"
        f"<dt>路線</dt><dd>{html.escape(b['route_name'])}</dd>"
        f"<dt>出発</dt><dd>{html.escape(str(b['depart_at']))}</dd>"
        f"<dt>乗車される方</dt><dd id='passenger-name'>{html.escape(b['passenger_name'])}</dd>"
        f"<dt>電話</dt><dd>{html.escape(b['passenger_phone'])}</dd>"
        f"<dt>メール</dt><dd>{html.escape(b['passenger_email'])}</dd>"
        f"<dt>座席数</dt><dd>{int(b['seat_count'])}</dd>"
        "</dl></body></html>"
    )
    return HTMLResponse(content=body, headers={"Cache-Control": "no-store"})


@app.post("/api/refund-accounts", status_code=201)
def register_refund_account(payload: RefundAccountIn, authorization: Optional[str] = Header(default=None)):
    with get_conn() as conn:
        member = require_member(conn, authorization)
        with conn.cursor() as cur:
            # 層4：口座番号はアプリ層で暗号化してから DB へ渡し、表示用の下4桁だけを別に持つ
            account_enc = encrypt_field(payload.account_number)
            cur.execute(
                """
                INSERT INTO refund_accounts (member_id, bank_code, branch_code, account_number_enc, account_last4, holder_kana)
                VALUES (%s, %s, %s, %s, %s, %s) RETURNING refund_id
                """,
                (member["member_id"], payload.bank_code, payload.branch_code, account_enc,
                 payload.account_number[-4:], payload.holder_kana),
            )
            refund_id = cur.fetchone()["refund_id"]
        conn.commit()
    return {"refund_id": refund_id, "account_last4": payload.account_number[-4:]}


@app.get("/api/refund-accounts/me")
def my_refund_accounts(authorization: Optional[str] = Header(default=None)):
    with get_conn() as conn:
        member = require_member(conn, authorization)
        with conn.cursor() as cur:
            cur.execute(
                """
                SELECT refund_id, bank_code, branch_code, account_last4, holder_kana
                FROM refund_accounts WHERE member_id = %s ORDER BY refund_id
                """,
                (member["member_id"],),
            )
            rows = cur.fetchall()
    return JSONResponse({"accounts": rows}, headers={"Cache-Control": "no-store"})


@app.get("/internal/link/reservations")
def link_reservations(
    x_link_client: Optional[str] = Header(default=None),
    x_link_key: Optional[str] = Header(default=None),
):
    """システム間の連携に使う機能（決済側から予約情報を引く）。"""
    if not x_link_client or not x_link_key:
        raise HTTPException(status_code=401, detail="link_credentials_required")
    with get_conn() as conn, conn.cursor() as cur:
        # 層2：有効フラグに加え、削除予定日（retire_by）を過ぎた許可は通さない（当日までは有効）
        cur.execute(
            """
            SELECT client_id FROM link_clients
            WHERE client_id = %s AND key_sha256 = %s AND enabled
              AND (retire_by IS NULL OR retire_by >= current_date)
            """,
            (x_link_client, sha256_hex(x_link_key)),
        )
        if cur.fetchone() is None:
            raise HTTPException(status_code=403, detail="link_client_not_allowed")
        cur.execute(
            """
            SELECT reservation_ref, applicant_name, companion_name, passport_no,
                   passport_expiry::text AS passport_expiry, nationality, flight_no, depart_date::text AS depart_date
            FROM air_reservations ORDER BY reservation_ref
            """
        )
        rows = cur.fetchall()
    return JSONResponse(
        {"client": x_link_client, "reservations": rows},
        headers={"Cache-Control": "no-store"},
    )

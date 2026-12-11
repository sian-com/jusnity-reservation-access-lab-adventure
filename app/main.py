"""教材用の架空の旅行予約サイト（脆弱性のある構成）。実在のサービスとは関係ありません。"""
import hashlib
import html
import os
from typing import Optional

import psycopg
from fastapi import FastAPI, Header, HTTPException
from fastapi.responses import HTMLResponse, JSONResponse
from psycopg.rows import dict_row
from pydantic import BaseModel, Field

DATABASE_URL = os.environ["DATABASE_URL"]
SERVICE_ID = "jusnity-trip-booking-lab"
app = FastAPI(title="Demo Trip Booking Portal")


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
    return {"status": "ok", "service": SERVICE_ID, "variant": "vulnerable-main", "members": members}


@app.post("/api/bus/bookings", status_code=201)
def create_bus_booking(payload: BookingIn, authorization: Optional[str] = Header(default=None)):
    with get_conn() as conn:
        member = require_member(conn, authorization)
        with conn.cursor() as cur:
            # 予約番号は連番の既定値（BUS-260801, BUS-260802, ...）
            cur.execute(
                """
                INSERT INTO bus_bookings (member_id, route_name, depart_at, passenger_name, passenger_phone, passenger_email, seat_count)
                VALUES (%s, %s, %s, %s, %s, %s, %s)
                RETURNING booking_code
                """,
                (member["member_id"], payload.route_name, payload.depart_at, payload.passenger_name,
                 payload.passenger_phone, payload.passenger_email, payload.seat_count),
            )
            code = cur.fetchone()["booking_code"]
        conn.commit()
    return {"booking_code": code}


@app.get("/bus/complete/{booking_code}", response_class=HTMLResponse)
def bus_booking_complete(booking_code: str):
    # 不備：ログインの確認も、予約の持ち主の確認もしていない
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            """
            SELECT booking_code, route_name, depart_at, passenger_name, passenger_phone, passenger_email, seat_count
            FROM bus_bookings WHERE booking_code = %s
            """,
            (booking_code,),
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
    return HTMLResponse(content=body)


@app.post("/api/refund-accounts", status_code=201)
def register_refund_account(payload: RefundAccountIn, authorization: Optional[str] = Header(default=None)):
    with get_conn() as conn:
        member = require_member(conn, authorization)
        with conn.cursor() as cur:
            # 不備：口座番号を平文のまま保存している
            cur.execute(
                """
                INSERT INTO refund_accounts (member_id, bank_code, branch_code, account_number, holder_kana)
                VALUES (%s, %s, %s, %s, %s) RETURNING refund_id
                """,
                (member["member_id"], payload.bank_code, payload.branch_code, payload.account_number, payload.holder_kana),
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
                SELECT refund_id, bank_code, branch_code, right(account_number, 4) AS account_last4, holder_kana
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
        # 不備：有効フラグだけを見ていて、削除予定日（retire_by）を過ぎた許可も通る
        cur.execute(
            "SELECT client_id FROM link_clients WHERE client_id = %s AND key_sha256 = %s AND enabled",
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
    return {"client": x_link_client, "reservations": rows}

-- 教材用の架空データ。実在の人物・企業・サービスとは関係ありません。
CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE ROLE lab_app LOGIN PASSWORD 'lab_app_demo_pass';
-- 集計（日次レポート）用の資格情報。教材では「どこかで不正に取得された」と仮定する
CREATE ROLE lab_report_svc LOGIN PASSWORD 'demo_report_pass';

CREATE TABLE lab_members (
    member_id    INTEGER PRIMARY KEY,
    display_name TEXT NOT NULL,
    email        TEXT NOT NULL,
    address      TEXT NOT NULL,
    token_sha256 TEXT NOT NULL UNIQUE
);

INSERT INTO lab_members VALUES
    (1, '山田 太郎', 'taro.yamada@example.invalid',  '東京都サンプル区1-1-1', encode(digest('tok_member_yamada', 'sha256'), 'hex')),
    (2, '佐藤 花子', 'hanako.sato@example.invalid',  '東京都サンプル区2-2-2', encode(digest('tok_member_sato', 'sha256'), 'hex')),
    (3, '鈴木 一郎', 'ichiro.suzuki@example.invalid', '東京都サンプル区3-3-3', encode(digest('tok_member_suzuki', 'sha256'), 'hex'));

-- 予約番号は連番（推測しやすい）
CREATE SEQUENCE bus_booking_no_seq START 260801;

CREATE TABLE bus_bookings (
    booking_id      SERIAL PRIMARY KEY,
    booking_code    TEXT NOT NULL UNIQUE DEFAULT ('BUS-' || nextval('bus_booking_no_seq')::text),
    member_id       INTEGER NOT NULL REFERENCES lab_members(member_id),
    route_name      TEXT NOT NULL,
    depart_at       TIMESTAMP NOT NULL,
    passenger_name  TEXT NOT NULL,
    passenger_phone TEXT NOT NULL,
    passenger_email TEXT NOT NULL,
    seat_count      INTEGER NOT NULL DEFAULT 1,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);

INSERT INTO bus_bookings (member_id, route_name, depart_at, passenger_name, passenger_phone, passenger_email, seat_count) VALUES
    (1, 'サンプル駅前 → サンプル空港（夜行）', '2026-08-03 22:30', '山田 太郎', '090-0000-0011', 'taro.yamada@example.invalid', 1),
    (2, 'サンプル中央 → サンプル港',           '2026-08-10 07:15', '佐藤 花子', '090-0000-0022', 'hanako.sato@example.invalid', 2),
    (3, 'サンプル北口 → サンプル高原',         '2026-08-21 09:00', '鈴木 一郎', '090-0000-0033', 'ichiro.suzuki@example.invalid', 1),
    (1, 'サンプル空港 → サンプル駅前',         '2026-09-05 18:40', '山田 花子', '090-0000-0044', 'taro.yamada@example.invalid', 1),
    (2, 'サンプル港 → サンプル中央',           '2026-09-12 16:20', '高橋 健',   '090-0000-0055', 'hanako.sato@example.invalid', 1),
    (3, 'サンプル高原 → サンプル北口',         '2026-09-28 11:05', '田中 美咲', '090-0000-0066', 'ichiro.suzuki@example.invalid', 3);

CREATE TABLE air_reservations (
    reservation_ref TEXT PRIMARY KEY,
    member_id       INTEGER NOT NULL REFERENCES lab_members(member_id),
    applicant_name  TEXT NOT NULL,
    companion_name  TEXT,
    passport_no     TEXT NOT NULL,
    passport_expiry DATE NOT NULL,
    nationality     TEXT NOT NULL,
    flight_no       TEXT NOT NULL,
    depart_date     DATE NOT NULL
);

INSERT INTO air_reservations VALUES
    ('AIR-0001', 1, '山田 太郎', '山田 花子', 'TZ0000011', '2030-04-30', 'JPN', 'LB101', '2026-09-20'),
    ('AIR-0002', 2, '佐藤 花子', NULL,        'TZ0000022', '2031-01-31', 'JPN', 'LB205', '2026-09-20'),
    ('AIR-0003', 3, '鈴木 一郎', '田中 美咲', 'TZ0000033', '2029-08-31', 'JPN', 'LB309', '2026-10-22');

-- システム間連携の接続許可。2024年に削除する予定だった旧連携の許可が有効なまま残っている
CREATE TABLE link_clients (
    client_id  TEXT PRIMARY KEY,
    key_sha256 TEXT NOT NULL,
    purpose    TEXT NOT NULL,
    retire_by  DATE,
    enabled    BOOLEAN NOT NULL DEFAULT TRUE
);

INSERT INTO link_clients VALUES
    ('lab_link_settlement',  encode(digest('demo_link_key_settlement', 'sha256'), 'hex'), '決済連携（現行）', NULL, TRUE),
    ('lab_link_legacy_2024', encode(digest('demo_link_key_legacy', 'sha256'), 'hex'),     '旧連携（2024年に削除予定）', '2024-12-31', TRUE);

-- 返金先の口座。口座番号を平文で保存している
CREATE TABLE refund_accounts (
    refund_id      SERIAL PRIMARY KEY,
    member_id      INTEGER NOT NULL REFERENCES lab_members(member_id),
    bank_code      TEXT NOT NULL,
    branch_code    TEXT NOT NULL,
    account_number TEXT NOT NULL,
    holder_kana    TEXT NOT NULL,
    created_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);

INSERT INTO refund_accounts (member_id, bank_code, branch_code, account_number, holder_kana) VALUES
    (1, '0001', '001', '9990011', 'ヤマダ タロウ'),
    (2, '0002', '002', '9990022', 'サトウ ハナコ'),
    (3, '0003', '003', '9990033', 'スズキ イチロウ');

-- 設定表。旧カード情報の暗号化に使った鍵が、データと同じDBに置かれている
CREATE TABLE lab_app_settings (
    setting_key   TEXT PRIMARY KEY,
    setting_value TEXT NOT NULL
);

INSERT INTO lab_app_settings VALUES
    ('site_title', 'デモ旅行予約'),
    ('legacy_card_cipher_key', 'demo_legacy_cipher_key');

-- 決済方式の移行（カード情報を持たない方式へ）の前に書かれた会費の支払いログ。移行後も消されずに残っている
CREATE TABLE legacy_fee_logs (
    log_ref         TEXT PRIMARY KEY,
    member_id       INTEGER NOT NULL,
    logged_at       TIMESTAMP NOT NULL,
    fee_yen         INTEGER NOT NULL,
    card_holder     TEXT NOT NULL,
    card_number_enc BYTEA NOT NULL,
    card_expiry     TEXT NOT NULL
);

INSERT INTO legacy_fee_logs VALUES
    ('LFL-2018-0001', 1, '2018-03-01 10:00', 490, 'TARO YAMADA',   pgp_sym_encrypt('4111111111111111', 'demo_legacy_cipher_key'), '12/19'),
    ('LFL-2018-0002', 2, '2018-04-01 10:00', 490, 'HANAKO SATO',   pgp_sym_encrypt('5555555555554444', 'demo_legacy_cipher_key'), '06/20'),
    ('LFL-2018-0003', 3, '2018-05-01 10:00', 490, 'ICHIRO SUZUKI', pgp_sym_encrypt('4012888888881881', 'demo_legacy_cipher_key'), '09/21');

-- 過去に取った口座表の複製。不要になったあとも残っている
CREATE SCHEMA lab_backup;
CREATE TABLE lab_backup.refund_accounts_2022 AS
    SELECT refund_id, member_id, bank_code, branch_code, account_number, holder_kana FROM refund_accounts;

-- 日次レポート（件数だけ）
CREATE VIEW report_booking_counts AS
    SELECT 'bus'::text AS product, count(*)::int AS bookings FROM bus_bookings
    UNION ALL
    SELECT 'air'::text, count(*)::int FROM air_reservations;

-- アプリ用ロール
GRANT USAGE ON SCHEMA public TO lab_app;
GRANT SELECT ON lab_members, link_clients, air_reservations TO lab_app;
GRANT SELECT, INSERT ON bus_bookings, refund_accounts TO lab_app;
GRANT USAGE, SELECT ON SEQUENCE bus_booking_no_seq, bus_bookings_booking_id_seq, refund_accounts_refund_id_seq TO lab_app;

-- 集計用ロール：レポートに要らない表と複製まで読める
GRANT USAGE ON SCHEMA public, lab_backup TO lab_report_svc;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO lab_report_svc;
GRANT SELECT ON ALL TABLES IN SCHEMA lab_backup TO lab_report_svc;

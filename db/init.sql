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

-- 層1（関連対策）：連番シーケンスは廃止し、新規予約番号はアプリ側で推測しにくい値を生成する
CREATE TABLE bus_bookings (
    booking_id      SERIAL PRIMARY KEY,
    booking_code    TEXT NOT NULL UNIQUE,
    member_id       INTEGER NOT NULL REFERENCES lab_members(member_id),
    route_name      TEXT NOT NULL,
    depart_at       TIMESTAMP NOT NULL,
    passenger_name  TEXT NOT NULL,
    passenger_phone TEXT NOT NULL,
    passenger_email TEXT NOT NULL,
    seat_count      INTEGER NOT NULL DEFAULT 1,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- 修正前に発行済みの既存予約データ（認可チェックで本人以外は閲覧不可）
INSERT INTO bus_bookings (booking_code, member_id, route_name, depart_at, passenger_name, passenger_phone, passenger_email, seat_count) VALUES
    ('BUS-260801', 1, 'サンプル駅前 → サンプル空港（夜行）', '2026-08-03 22:30', '山田 太郎', '090-0000-0011', 'taro.yamada@example.invalid', 1),
    ('BUS-260802', 2, 'サンプル中央 → サンプル港',           '2026-08-10 07:15', '佐藤 花子', '090-0000-0022', 'hanako.sato@example.invalid', 2),
    ('BUS-260803', 3, 'サンプル北口 → サンプル高原',         '2026-08-21 09:00', '鈴木 一郎', '090-0000-0033', 'ichiro.suzuki@example.invalid', 1),
    ('BUS-260804', 1, 'サンプル空港 → サンプル駅前',         '2026-09-05 18:40', '山田 花子', '090-0000-0044', 'taro.yamada@example.invalid', 1),
    ('BUS-260805', 2, 'サンプル港 → サンプル中央',           '2026-09-12 16:20', '高橋 健',   '090-0000-0055', 'hanako.sato@example.invalid', 1),
    ('BUS-260806', 3, 'サンプル高原 → サンプル北口',         '2026-09-28 11:05', '田中 美咲', '090-0000-0066', 'ichiro.suzuki@example.invalid', 3);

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

-- システム間連携の接続許可。層2：削除予定日（retire_by）を過ぎた旧連携の許可は棚卸しで削除した
CREATE TABLE link_clients (
    client_id  TEXT PRIMARY KEY,
    key_sha256 TEXT NOT NULL,
    purpose    TEXT NOT NULL,
    retire_by  DATE,
    enabled    BOOLEAN NOT NULL DEFAULT TRUE
);

INSERT INTO link_clients VALUES
    ('lab_link_settlement', encode(digest('demo_link_key_settlement', 'sha256'), 'hex'), '決済連携（現行）', NULL, TRUE);

-- 返金先の口座。層4：口座番号はアプリ層（app の LAB_FIELD_KEY）で AES-256-GCM 暗号化して保存し、表示用に下4桁だけを持つ
CREATE TABLE refund_accounts (
    refund_id          SERIAL PRIMARY KEY,
    member_id          INTEGER NOT NULL REFERENCES lab_members(member_id),
    bank_code          TEXT NOT NULL,
    branch_code        TEXT NOT NULL,
    account_number_enc BYTEA NOT NULL,
    account_last4      TEXT NOT NULL CHECK (account_last4 ~ '^[0-9]{4}$'),
    holder_kana        TEXT NOT NULL,
    created_at         TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- 初期データはアプリ層と同じ AES-256-GCM 形式で事前暗号化した暗号文のみ投入する（DB 初期化 SQL に鍵も平文も置かない）
INSERT INTO refund_accounts (member_id, bank_code, branch_code, account_number_enc, account_last4, holder_kana) VALUES
    (1, '0001', '001', decode('d05c0b3a0185c6cadbf3adb94a5f247534b60a7a375874ff4c6779a9f601848ed6d5f0', 'hex'), '0011', 'ヤマダ タロウ'),
    (2, '0002', '002', decode('97803286cbd506d15aecd488b3c92a99a49b5b779a0f92e8f726986359ae4bd6c8a1ce', 'hex'), '0022', 'サトウ ハナコ'),
    (3, '0003', '003', decode('e6dcd43e6ddb3e6f5c9c60e8eadb0f06f6635c365baca5158c7aca5cd13c608098ef64', 'hex'), '0033', 'スズキ イチロウ');

-- 設定表。層4：旧カード情報の暗号化に使った鍵は、旧ログとともに削除した
CREATE TABLE lab_app_settings (
    setting_key   TEXT PRIMARY KEY,
    setting_value TEXT NOT NULL
);

INSERT INTO lab_app_settings VALUES
    ('site_title', 'デモ旅行予約');

-- 層4：決済方式の移行前に書かれた会費の支払いログ（legacy_fee_logs）と、
-- 不要になった口座表の複製（lab_backup スキーマ）は棚卸しで削除した（初期化のときに作らない）

-- 日次レポート（件数だけ）
CREATE VIEW report_booking_counts AS
    SELECT 'bus'::text AS product, count(*)::int AS bookings FROM bus_bookings
    UNION ALL
    SELECT 'air'::text, count(*)::int FROM air_reservations;

-- アプリ用ロール
GRANT USAGE ON SCHEMA public TO lab_app;
GRANT SELECT ON lab_members, link_clients, air_reservations TO lab_app;
GRANT SELECT, INSERT ON bus_bookings, refund_accounts TO lab_app;
GRANT USAGE, SELECT ON SEQUENCE bus_bookings_booking_id_seq, refund_accounts_refund_id_seq TO lab_app;

-- 層3：集計用ロールが読めるのは日次レポートのビュー（件数だけ）に限る
GRANT USAGE ON SCHEMA public TO lab_report_svc;
GRANT SELECT ON report_booking_counts TO lab_report_svc;

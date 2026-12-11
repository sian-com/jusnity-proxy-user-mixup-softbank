-- 教材用の架空データだけを入れる（実在の人・会社・回線とは関係ない）。

-- 契約者（会員ページで見える情報）
CREATE TABLE lab_subscribers (
    subscriber_id integer PRIMARY KEY,
    home_line_id  text    NOT NULL UNIQUE,
    msisdn        text    NOT NULL UNIQUE,
    full_name     text    NOT NULL,
    address       text    NOT NULL,
    birth_date    date    NOT NULL,
    plan_name     text    NOT NULL,
    bill_amount   integer NOT NULL
);

-- 回線から契約者を引く対応表（バックエンドが使う）
CREATE TABLE lab_line_routes (
    line_id       text    PRIMARY KEY,
    subscriber_id integer NOT NULL REFERENCES lab_subscribers (subscriber_id)
);

-- 回線認証の入口：端末が持つ回線の鍵から回線を引く（プロキシが使う）
CREATE TABLE lab_sim_lines (
    sim_key   text    PRIMARY KEY,
    line_id   text    NOT NULL UNIQUE,
    is_active boolean NOT NULL DEFAULT TRUE
);

-- 取り違えを見つけたときの通知の記録（個人情報は入れない）
CREATE TABLE lab_proxy_alerts (
    alert_id         bigserial   PRIMARY KEY,
    detected_at      timestamptz NOT NULL DEFAULT now(),
    alert_kind       text        NOT NULL,
    request_id       text,
    expected_line_id text,
    returned_line_id text,
    request_path     text
);

INSERT INTO lab_subscribers (subscriber_id, home_line_id, msisdn, full_name, address, birth_date, plan_name, bill_amount) VALUES
    (1, 'L-0001', '090-0000-0001', '山田 太郎', '東京都サンプル区サンプル町1-1-1', '1990-04-01', 'デモプランS', 2980),
    (2, 'L-0002', '090-0000-0002', '佐藤 花子', '東京都サンプル区サンプル町2-2-2', '1992-05-12', 'デモプランM', 4980),
    (3, 'L-0003', '090-0000-0003', '鈴木 一郎', '東京都サンプル区サンプル町3-3-3', '1985-07-23', 'デモプランL', 6980),
    (4, 'L-0004', '090-0000-0004', '高橋 美咲', '東京都サンプル区サンプル町4-4-4', '1998-10-30', 'デモプランS', 3180),
    (5, 'L-0005', '090-0000-0005', '田中 健太', '東京都サンプル区サンプル町5-5-5', '1979-01-15', 'デモプランM', 5280),
    (6, 'L-0006', '090-0000-0006', '伊藤 彩',   '東京都サンプル区サンプル町6-6-6', '2001-03-08', 'デモプランL', 7180),
    (7, 'L-0007', '090-0000-0007', '渡辺 誠',   '東京都サンプル区サンプル町7-7-7', '1988-12-24', 'デモプランS', 2780),
    (8, 'L-0008', '090-0000-0008', '中村 陽子', '東京都サンプル区サンプル町8-8-8', '1995-06-19', 'デモプランM', 4580);

INSERT INTO lab_line_routes (line_id, subscriber_id) VALUES
    ('L-0001', 1), ('L-0002', 2), ('L-0003', 3), ('L-0004', 4),
    ('L-0005', 5), ('L-0006', 6), ('L-0007', 7), ('L-0008', 8);

INSERT INTO lab_sim_lines (sim_key, line_id, is_active) VALUES
    ('sim-demo-0001', 'L-0001', TRUE), ('sim-demo-0002', 'L-0002', TRUE),
    ('sim-demo-0003', 'L-0003', TRUE), ('sim-demo-0004', 'L-0004', TRUE),
    ('sim-demo-0005', 'L-0005', TRUE), ('sim-demo-0006', 'L-0006', TRUE),
    ('sim-demo-0007', 'L-0007', TRUE), ('sim-demo-0008', 'L-0008', TRUE),
    ('sim-demo-0099', 'L-0099', FALSE);

-- 接続ロール（テーブルと操作を絞る）
REVOKE ALL ON SCHEMA public FROM PUBLIC;
REVOKE ALL ON DATABASE lab_line_portal FROM PUBLIC;

CREATE ROLE lab_api LOGIN PASSWORD 'lab_api_demo_pass';
GRANT CONNECT ON DATABASE lab_line_portal TO lab_api;
GRANT USAGE ON SCHEMA public TO lab_api;
GRANT SELECT ON lab_subscribers, lab_line_routes TO lab_api;

CREATE ROLE lab_proxy LOGIN PASSWORD 'lab_proxy_demo_pass';
GRANT CONNECT ON DATABASE lab_line_portal TO lab_proxy;
GRANT USAGE ON SCHEMA public TO lab_proxy;
GRANT SELECT ON lab_sim_lines TO lab_proxy;
GRANT INSERT ON lab_proxy_alerts TO lab_proxy;
GRANT USAGE ON SEQUENCE lab_proxy_alerts_alert_id_seq TO lab_proxy;

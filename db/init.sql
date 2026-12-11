-- 教材用の架空データだけを入れる（実在の学校・個人・認証情報は使わない）
CREATE ROLE lab_app LOGIN PASSWORD 'lab_app_demo_pass';

CREATE TABLE lab_schools (
    school_id   INTEGER PRIMARY KEY,
    school_name TEXT NOT NULL
);

-- 学校の担当者（教材用の固定トークン。実運用ではハッシュ保存と失効が要る）
CREATE TABLE lab_staff (
    staff_id     INTEGER PRIMARY KEY,
    school_id    INTEGER NOT NULL REFERENCES lab_schools(school_id),
    display_name TEXT NOT NULL,
    api_token    TEXT NOT NULL UNIQUE
);

-- 申込フォームの設定
--   overview_visible：申込ページから「登録状況」（ほかの人の登録情報の概要）を誰でも見られるようにする設定
--   solution では既定値も既存のフォームも無効（層1）。登録状況の画面そのものは担当者だけが見られる（層2）
CREATE TABLE lab_forms (
    form_id          SERIAL PRIMARY KEY,
    form_code        TEXT NOT NULL UNIQUE,
    school_id        INTEGER NOT NULL REFERENCES lab_schools(school_id),
    title            TEXT NOT NULL,
    notice           TEXT NOT NULL DEFAULT '',
    is_closed        BOOLEAN NOT NULL DEFAULT FALSE,
    overview_visible BOOLEAN NOT NULL DEFAULT FALSE  -- 層1：既定で無効
);

CREATE TABLE lab_entries (
    entry_id         SERIAL PRIMARY KEY,
    form_id          INTEGER NOT NULL REFERENCES lab_forms(form_id),
    applicant_name   TEXT NOT NULL,
    participant_name TEXT NOT NULL,
    school_name      TEXT NOT NULL,
    grade            TEXT NOT NULL,
    phone            TEXT NOT NULL,
    created_at       TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- 閲覧の記録（誰が・どのフォームの・どの画面を・許可/拒否）。個人情報とトークンは書かない
CREATE TABLE lab_access_log (
    log_id      SERIAL PRIMARY KEY,
    staff_id    INTEGER,
    form_code   TEXT NOT NULL,
    action      TEXT NOT NULL,
    decision    TEXT NOT NULL,
    http_status INTEGER NOT NULL,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

INSERT INTO lab_schools (school_id, school_name) VALUES
    (1, 'デモ県立サンプル高校'),
    (2, 'デモ県立見本高校');

INSERT INTO lab_staff (staff_id, school_id, display_name, api_token) VALUES
    (1, 1, 'サンプル高校 担当者', 'tok_staff_school_a'),
    (2, 2, '見本高校 担当者', 'tok_staff_school_b');

INSERT INTO lab_forms (form_code, school_id, title, notice, is_closed, overview_visible) VALUES
    ('form-a1', 1, '授業見学 申込フォーム', '', FALSE, FALSE),
    ('form-a2', 1, '学校説明会 申込フォーム', '', FALSE, FALSE),
    ('form-b1', 2, '授業見学 申込フォーム', '', FALSE, FALSE);

-- form-a1：架空の登録 207件（自動生成 200件＋名前付き 7件）
INSERT INTO lab_entries (form_id, applicant_name, participant_name, school_name, grade, phone)
SELECT 1,
       '保護者 見本' || lpad(g::text, 3, '0'),
       '生徒 見本' || lpad(g::text, 3, '0'),
       'サンプル区立第' || ((g % 5) + 1)::text || '中学校',
       '中学' || ((g % 3) + 1)::text || '年',
       '090-0000-00' || lpad((g % 100)::text, 2, '0')
FROM generate_series(1, 200) AS g;

INSERT INTO lab_entries (form_id, applicant_name, participant_name, school_name, grade, phone) VALUES
    (1, '山田 太郎', '山田 一郎', '東京都サンプル区立第一中学校', '中学3年', '090-0000-0011'),
    (1, '佐藤 花子', '佐藤 次郎', '東京都サンプル区立第二中学校', '中学3年', '090-0000-0012'),
    (1, '鈴木 一郎', '鈴木 美咲', '東京都サンプル区立第三中学校', '中学2年', '090-0000-0013'),
    (1, '高橋 健', '高橋 彩', '東京都サンプル区立第一中学校', '中学3年', '090-0000-0014'),
    (1, '田中 恵', '田中 翔', '東京都サンプル区立第四中学校', '中学1年', '090-0000-0015'),
    (1, '伊藤 直子', '伊藤 陽菜', '東京都サンプル区立第二中学校', '中学3年', '090-0000-0016'),
    (1, '渡辺 誠', '渡辺 蓮', '東京都サンプル区立第五中学校', '中学2年', '090-0000-0017'),
    (3, '中村 彩', '中村 優', '東京都サンプル区立第六中学校', '中学3年', '090-0000-0021');

-- アプリ用ロールの権限（列と操作を絞る。記録表は INSERT だけ）
REVOKE ALL ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO lab_app;
GRANT SELECT ON lab_schools, lab_staff, lab_forms TO lab_app;
GRANT UPDATE (notice, is_closed, overview_visible) ON lab_forms TO lab_app;
GRANT SELECT, INSERT ON lab_entries TO lab_app;
GRANT USAGE ON SEQUENCE lab_entries_entry_id_seq TO lab_app;
GRANT INSERT ON lab_access_log TO lab_app;
GRANT USAGE ON SEQUENCE lab_access_log_log_id_seq TO lab_app;

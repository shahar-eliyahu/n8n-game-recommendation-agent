-- =============================================================
-- n8n AI Game Recommendation Agent — Database Schema
-- PostgreSQL 13+ (gen_random_uuid() is built in from v13)
--
-- Mirrors the verified live schema: five tables, six indexes
-- (primary keys plus one unique constraint). No custom triggers.
-- =============================================================

-- -------------------------------------------------------------
-- users
-- One row per agent user. The Game Agent's "Resolve User" node
-- must be configured with an id that exists in this table.
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS users (
    id          UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    created_at  TIMESTAMPTZ NOT NULL    DEFAULT now()
);

-- -------------------------------------------------------------
-- games — IGDB cache
-- Local copy of IGDB game names to reduce API calls.
-- Entries older than 30 days are treated as stale and refreshed
-- by the workflows on next access.
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS games (
    igdb_id         BIGINT      PRIMARY KEY,
    name            TEXT        NOT NULL,
    last_synced_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- -------------------------------------------------------------
-- user_games — personal game library
-- One row per (user, game) pair, written via UPSERT on the
-- unique (user_id, igdb_game_id) constraint.
--
-- Notes:
--   * igdb_game_id has no foreign key to games; the workflows
--     populate the cache before or alongside library writes.
--   * updated_at is NOT refreshed automatically: there is no
--     trigger, and the current UPSERT does not set it, so it
--     reflects the insert time.
--   * rating is SMALLINT; non-integer input is rounded on insert.
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS user_games (
    id            UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id       UUID        NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    igdb_game_id  BIGINT      NOT NULL,
    status        TEXT        NOT NULL DEFAULT 'unknown'
                              CHECK (status IN ('unknown', 'want_to_play', 'playing', 'completed', 'dropped')),
    rating        SMALLINT    CHECK (rating >= 1 AND rating <= 10),
    review        TEXT,
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT user_games_user_id_igdb_game_id_key UNIQUE (user_id, igdb_game_id)
);

-- -------------------------------------------------------------
-- error_logs
-- Written by the Game Agent's inline error branch and by the
-- "Game Agent Error Handler" workflow.
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS error_logs (
    id             BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    workflow_name  TEXT        NOT NULL,
    node_name      TEXT,
    execution_id   TEXT,
    error_message  TEXT        NOT NULL,
    created_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- -------------------------------------------------------------
-- n8n_chat_histories — persistent chat memory
-- Used by the Postgres Chat Memory node. n8n creates this table
-- automatically (id, session_id, message) if it does not exist.
-- The created_at column is NOT created by n8n; it was added
-- manually. Creating the table here up front includes it.
-- If n8n already created the table, add the column with:
--   ALTER TABLE n8n_chat_histories
--       ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ NOT NULL DEFAULT now();
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS n8n_chat_histories (
    id          SERIAL       PRIMARY KEY,
    session_id  VARCHAR(255) NOT NULL,
    message     JSONB        NOT NULL,
    created_at  TIMESTAMPTZ  NOT NULL DEFAULT now()
);

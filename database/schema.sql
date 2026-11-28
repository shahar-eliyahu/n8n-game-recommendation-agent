-- =============================================================
-- n8n AI Game Recommendation Agent — Database Schema
-- PostgreSQL
-- =============================================================

-- Games cache table
-- Stores IGDB game metadata locally to reduce redundant API calls.
-- Records are considered stale after 30 days and refreshed on next access.
CREATE TABLE IF NOT EXISTS games (
    igdb_id         BIGINT      PRIMARY KEY,
    name            TEXT        NOT NULL,
    last_synced_at  TIMESTAMPTZ
);

-- User game library table
-- Stores each user's personal game history, status, rating, and review.
-- One row per (user, game) pair; updated via UPSERT to preserve existing data.
CREATE TABLE IF NOT EXISTS user_games (
    user_id         UUID        NOT NULL,
    igdb_game_id    BIGINT      NOT NULL REFERENCES games (igdb_id),
    status          TEXT        NOT NULL DEFAULT 'unknown'
                                CHECK (status IN ('unknown', 'want_to_play', 'playing', 'completed', 'dropped')),
    rating          NUMERIC(3, 1)
                                CHECK (rating IS NULL OR (rating >= 1 AND rating <= 10)),
    review          TEXT,
    PRIMARY KEY (user_id, igdb_game_id)
);

-- Index for fast user library lookups
CREATE INDEX IF NOT EXISTS idx_user_games_user_id ON user_games (user_id);

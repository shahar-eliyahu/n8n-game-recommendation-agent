# n8n AI Game Recommendation Agent

A conversational AI agent built with n8n that helps users discover PC games and manage a personal game library. The agent communicates entirely in **Hebrew**, understands natural language, and remembers your gaming history across conversations.

---

## Architecture

```mermaid
flowchart TD
    User(["User (Chat)"])
    Agent["Game Agent\n(AI Agent node + Gemini)"]
    IGDB["IGDB API\n(game database)"]
    SaveWF["Save User Game\n(sub-workflow)"]
    GetWF["Get User Profile\n(sub-workflow)"]
    DB[("PostgreSQL\ngames + user_games")]

    User -->|chat message| Agent
    Agent -->|search / find| IGDB
    Agent -->|save / update| SaveWF
    Agent -->|read library| GetWF
    SaveWF -->|verify game| IGDB
    SaveWF -->|upsert| DB
    GetWF -->|query| DB
    GetWF -->|refresh stale cache| IGDB
    GetWF -->|return profile| Agent
    Agent -->|Hebrew response| User
```

---

## Workflows

### 1. Game Agent (`workflows/game-agent.json`)

The main entry point. Triggered by an incoming chat message.

| Component | Detail |
|---|---|
| Trigger | Chat (webhook) |
| LLM | Google Gemini Flash Lite |
| Memory | Buffer Window (in-session) |
| Max iterations | 10 |

The agent reads the conversation, decides which tools to call, and replies in Hebrew.

#### Tools

| Tool | Type | Purpose |
|---|---|---|
| **Search IGDB Games** | HTTP Request | Genre/theme-based game discovery for recommendations. Accepts full IGDB APIcalypse queries; returns up to 10 candidates. |
| **Find Game in IGDB** | HTTP Request | Identify a specific game by title before saving it to the library. Returns up to 10 candidates; the agent picks the correct match. |
| **Get User Profile** | Workflow call | Read the user's saved game library (status, rating, review) from PostgreSQL. |
| **Call 'Save User Game'** | Workflow call | Create or update a game record in the user's library. Accepts `status`, `rating`, and `review`; uses smart UPSERT to preserve existing data. |

---

### 2. Save User Game (`workflows/save-user-game.json`)

Sub-workflow called by the agent whenever the user updates their library.

**Flow:**
1. Receive `user_id`, `igdb_game_id`, `status`, `rating`, `review`
2. Check the local `games` cache (fresh = synced within 30 days)
3. If stale or missing → verify the game against the IGDB API and update the cache
4. UPSERT into `user_games`:
   - Status: preserved if new value is `unknown` or empty
   - Rating: never overwritten with null
   - Review: appended to existing text rather than replaced

---

### 3. Get User Profile (`workflows/get-user-profile.json`)

Sub-workflow called by the agent to load a user's game history.

**Flow:**
1. Receive `user_id`
2. JOIN `user_games` with `games` cache for all records belonging to the user
3. For any game whose cache entry is stale or missing → fetch from IGDB and refresh the cache
4. Return the enriched list (game name, status, rating, review)

---

## Database Schema

See [`database/schema.sql`](database/schema.sql) for the full `CREATE TABLE` statements.

### `games` — IGDB cache

| Column | Type | Description |
|---|---|---|
| `igdb_id` | BIGINT PK | IGDB game identifier |
| `name` | TEXT | Game title |
| `last_synced_at` | TIMESTAMPTZ | When the record was last fetched from IGDB |

### `user_games` — Personal library

| Column | Type | Description |
|---|---|---|
| `user_id` | UUID | Identifies the user |
| `igdb_game_id` | BIGINT FK | References `games.igdb_id` |
| `status` | TEXT | One of: `unknown`, `want_to_play`, `playing`, `completed`, `dropped` |
| `rating` | NUMERIC(3,1) | User rating 1–10, nullable |
| `review` | TEXT | User's personal notes, nullable |

---

## Tech Stack

| Component | Technology |
|---|---|
| Automation platform | [n8n](https://n8n.io) |
| LLM | Google Gemini (via n8n Gemini node) |
| Game data | [IGDB API](https://api-docs.igdb.com/) (Twitch OAuth2) |
| Database | PostgreSQL |
| Language | Hebrew (agent system prompt) |

---

## Setup

### Prerequisites

- n8n instance (self-hosted or cloud)
- PostgreSQL database
- [IGDB / Twitch developer app](https://api-docs.igdb.com/#getting-started) (for Client-ID and OAuth2 token)
- Google Gemini API key

### 1. Create the database tables

Run the SQL in [`database/schema.sql`](database/schema.sql) against your PostgreSQL database:

```bash
psql -h YOUR_DB_HOST -U YOUR_DB_USER -d YOUR_DB_NAME -f database/schema.sql
```

### 2. Add credentials in n8n

Create the following credentials inside n8n before importing the workflows:

| Credential type | Used by | What to fill in |
|---|---|---|
| **Google Gemini (PaLM) API** | Game Agent | Your Gemini API key (`YOUR_GEMINI_API_KEY`) |
| **Generic OAuth2** | All IGDB HTTP nodes | Twitch OAuth2 — Client ID (`YOUR_IGDB_CLIENT_ID`) and Client Secret (`YOUR_IGDB_CLIENT_SECRET`), token URL: `https://id.twitch.tv/oauth2/token` |
| **PostgreSQL** | Save User Game, Get User Profile | Host, port, database, username, password |

### 3. Import workflows

Import in this order so sub-workflow IDs exist before the agent references them:

1. `workflows/get-user-profile.json`
2. `workflows/save-user-game.json`
3. `workflows/game-agent.json`

In n8n: **Settings → Import from file** (or drag-and-drop onto the canvas).

### 4. Update workflow references and re-select credentials in Game Agent

After import, n8n assigns new IDs to all workflows and clears credential links. You must manually re-link everything inside **Game Agent**:

**Re-link sub-workflows** — open each Workflow tool node and select the correct workflow:

- **Get User Profile** tool → select your imported *Get User Profile* workflow
- **Call 'Save User Game'** tool → select your imported *Save User Game* workflow

> The `Call 'Save User Game'` tool node in particular must be re-linked after every fresh import — n8n does not resolve the workflow reference automatically.

**Re-select credentials** — open every HTTP Request node and every Postgres node in all three workflows and re-select the matching credential from the dropdown. Imported workflows lose their credential bindings and will fail silently if this step is skipped:

| Workflow | Node | Credential type |
|---|---|---|
| Game Agent | Search IGDB Games | Generic OAuth2 (IGDB) |
| Game Agent | Find Game in IGDB | Generic OAuth2 (IGDB) |
| Game Agent | Google Gemini Chat Model | Google Gemini (PaLM) API |
| Save User Game | Verify Game in IGDB | Generic OAuth2 (IGDB) |
| Save User Game | Check Game Cache | PostgreSQL |
| Save User Game | Save Game to Cache | PostgreSQL |
| Save User Game | Save User Game to DB | PostgreSQL |
| Get User Profile | Fetch Game from IGDB | Generic OAuth2 (IGDB) |
| Get User Profile | Get User Games | PostgreSQL |
| Get User Profile | Save Game to Cache | PostgreSQL |
| Get User Profile | Get Updated Game Profile | PostgreSQL |

### 5. Set your User ID

In **Game Agent**, open both Workflow tool nodes and replace `YOUR_USER_ID` with your actual user UUID. This is the identifier stored in the `user_games` table.

### 6. Set your IGDB Client-ID header

In **Game Agent**, open the **Search IGDB Games** and **Find Game in IGDB** nodes and replace `YOUR_IGDB_CLIENT_ID` with your actual Twitch/IGDB client ID. Do the same in the **Verify Game in IGDB** and **Fetch Game from IGDB** nodes inside the two sub-workflows.

> The OAuth2 Bearer token is handled automatically by the credential you configured in step 2.

### 7. Activate and test

Activate all three workflows. Open the **Game Agent** chat interface and send a message in Hebrew.

---

## Roadmap

- **Multi-user support via session ID** — replace the hardcoded `user_id` with a dynamic value derived from the chat session identifier, allowing multiple users to maintain separate libraries without code changes.
- **Richer game cache** — store genres, platforms, themes, and release dates from IGDB to enable preference-based filtering without extra API calls.
- **Preference model** — persist inferred genre and style preferences per user and use them to rank recommendations.
- **Ratings summary** — expose aggregate stats (average rating, most-played genres) from the user's library.
- **Platform filter** — let users restrict recommendations to games available on a specific platform.

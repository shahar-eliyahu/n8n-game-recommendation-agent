# n8n AI Game Recommendation Agent

A conversational AI agent built with n8n that recommends PC games and maintains a personal game library. It converses in **Hebrew**, looks up games in the IGDB API, stores the user's library and conversation history in PostgreSQL, and logs failures centrally.

## Features

- **Conversational recommendations** — a Gemini-powered agent searches IGDB and suggests up to three PC games with short explanations.
- **Personal game library** — status, rating, and review per game, saved with an UPSERT that never overwrites existing data with empty values.
- **Persistent chat memory** — conversation history stored in PostgreSQL per user and chat session.
- **Server-side user resolution** — the user ID is injected into every tool call by the workflow, never chosen by the model.
- **IGDB cache** — game names cached for 30 days; stale entries refreshed in batches of up to 500 IDs with rate-limited requests and a single bulk write.
- **Centralized error handling** — failures are logged to `error_logs`, and the user receives a Hebrew fallback message when the agent fails.

## Architecture

```mermaid
flowchart LR
    User(["User"]) --> Agent["Game Agent<br/>(Gemini + tools)"]
    Agent <--> Memory[("Chat memory")]
    Agent --> IGDB["IGDB API"]
    Agent --> Get["Get User Profile"]
    Agent --> Save["Save User Game"]
    Get --> DB[("PostgreSQL")]
    Save --> DB
    Get --> IGDB
    Save --> IGDB
    Agent -. failure .-> Err["Error Handler"]
    Get -. failure .-> Err
    Save -. failure .-> Err
    Err --> DB
```

| Workflow | File | Role |
|---|---|---|
| Game Agent | [`workflows/game-agent.json`](workflows/game-agent.json) | Chat entry point: user resolution, AI agent, memory, tools, inline error fallback |
| Get User Profile | [`workflows/get-user-profile.json`](workflows/get-user-profile.json) | Reads the library and refreshes stale cache entries in batches |
| Save User Game | [`workflows/save-user-game.json`](workflows/save-user-game.json) | Verifies the game and upserts the library entry |
| Game Agent Error Handler | [`workflows/game-agent-error-handler.json`](workflows/game-agent-error-handler.json) | Logs failed executions to `error_logs` |

Detailed flows, data model, and known limitations: **[docs/architecture.md](docs/architecture.md)**.

## Tech stack

| Component | Technology |
|---|---|
| Automation | [n8n](https://n8n.io) (AI Agent, Postgres Chat Memory, sub-workflows) |
| LLM | Google Gemini Flash Lite |
| Game data | [IGDB API](https://api-docs.igdb.com/) via Twitch OAuth2 |
| Database | PostgreSQL 13+ |

## Database

[`database/schema.sql`](database/schema.sql) creates five tables:

| Table | Purpose |
|---|---|
| `users` | Agent users (UUID primary key) |
| `games` | IGDB cache: `igdb_id`, `name`, `last_synced_at` |
| `user_games` | Library entries: `status`, `rating` (1–10, integer), `review`; unique per `(user_id, igdb_game_id)` |
| `error_logs` | Workflow name, node, execution ID, and message for each logged failure |
| `n8n_chat_histories` | Chat memory used by the Postgres Chat Memory node |

n8n creates `n8n_chat_histories` automatically without a `created_at` column; this project adds that column manually, and the schema file includes it. `user_games.updated_at` is not updated automatically by the current implementation.

## Setup

### Prerequisites

- n8n instance (self-hosted or cloud)
- PostgreSQL 13 or newer
- [Twitch developer application](https://api-docs.igdb.com/#getting-started) for IGDB access
- Google Gemini API key

### 1. Create the schema

```bash
psql -h YOUR_DB_HOST -U YOUR_DB_USER -d YOUR_DB_NAME -f database/schema.sql
```

If n8n has already created `n8n_chat_histories`, add the timestamp column:

```sql
ALTER TABLE n8n_chat_histories
    ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ NOT NULL DEFAULT now();
```

### 2. Create a user

```sql
INSERT INTO users DEFAULT VALUES RETURNING id;
```

Keep the returned UUID for step 6. Library writes fail if the configured user does not exist.

### 3. Create credentials in n8n

| Credential | Configuration |
|---|---|
| Google Gemini (PaLM) API | Your Gemini API key |
| Generic OAuth2 API (IGDB) | Grant type *Client Credentials*; access token URL `https://id.twitch.tv/oauth2/token`; your Twitch client ID and secret |
| Postgres | Connection details for the database from step 1 |

### 4. Import the workflows

Import in this order so referenced workflows exist first:

1. `workflows/game-agent-error-handler.json`
2. `workflows/get-user-profile.json`
3. `workflows/save-user-game.json`
4. `workflows/game-agent.json`

### 5. Assign credentials

Imported workflows do not include credentials. Select them on each node:

| Workflow | Node | Credential |
|---|---|---|
| Game Agent | Google Gemini Chat Model | Gemini |
| Game Agent | Postgres Chat Memory, Log Agent Error | Postgres |
| Game Agent | Search IGDB Games, Find Game in IGDB | IGDB OAuth2 |
| Get User Profile | Load User Library, Save Games to Cache, Reload User Library | Postgres |
| Get User Profile | Fetch Games from IGDB | IGDB OAuth2 |
| Save User Game | Check Game Cache, Save Game to Cache, Save User Game to DB | Postgres |
| Save User Game | Verify Game in IGDB | IGDB OAuth2 |
| Game Agent Error Handler | Save Error Log | Postgres |

### 6. Replace placeholders

| Placeholder | Where | Value |
|---|---|---|
| `YOUR_USER_ID` | Game Agent → Resolve User | UUID from step 2 |
| `YOUR_IGDB_CLIENT_ID` | Search IGDB Games, Find Game in IGDB, Fetch Games from IGDB, Verify Game in IGDB (`Client-ID` header) | Your Twitch client ID |
| `YOUR_GET_USER_PROFILE_WORKFLOW_ID` | Game Agent → Get User Profile tool | Select the imported workflow |
| `YOUR_SAVE_USER_GAME_WORKFLOW_ID` | Game Agent → Call 'Save User Game' tool | Select the imported workflow |
| `YOUR_ERROR_HANDLER_WORKFLOW_ID` | Workflow settings → Error Workflow in Game Agent, Get User Profile, Save User Game | Select *Game Agent Error Handler* |

### 7. Activate and test

Activate the workflows and open the Game Agent chat. Send a message in Hebrew, for example asking for a recommendation or telling the agent about a game you finished.

## Known limitations

The implementation currently supports a **single configured user**; all chat sessions share that user's library. Other limitations (unmaintained `updated_at`, integer ratings, appended reviews, unmatched IGDB IDs, static fallback message) are listed in [docs/architecture.md](docs/architecture.md#known-limitations).

## Roadmap

Planned, not yet implemented:

- **RAG** — retrieval-augmented generation over game data and user feedback
- **Embeddings** — vector representations of games and reviews
- **Vector search** — similarity-based game discovery
- **Recommendation engine** — dedicated scoring and ranking of candidates
- **Multi-user resolution** — derive the user from the chat session or authentication
- **Richer game cache** — genres, themes, platforms, and release dates from IGDB

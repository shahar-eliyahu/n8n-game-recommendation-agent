# Architecture

This document describes the implemented system: four n8n workflows backed by PostgreSQL and the IGDB API. Planned features are listed separately at the end and are **not** part of the current implementation.

---

## System overview

```mermaid
flowchart TD
    User(["User (n8n Chat)"])

    subgraph GA["Game Agent"]
        Trigger["Chat Trigger"]
        Resolve["Resolve User"]
        Agent["AI Agent<br/>Gemini Flash Lite"]
        Memory["Postgres Chat Memory"]
        LogErr["Log Agent Error"]
        Fallback["Return Error Response"]
    end

    GetWF["Get User Profile<br/>(sub-workflow)"]
    SaveWF["Save User Game<br/>(sub-workflow)"]
    ErrWF["Game Agent Error Handler"]
    IGDB["IGDB API"]
    DB[("PostgreSQL")]

    User --> Trigger --> Resolve --> Agent
    Memory <--> Agent
    Agent -- "Search IGDB Games /<br/>Find Game in IGDB" --> IGDB
    Agent -- tool --> GetWF
    Agent -- tool --> SaveWF
    Agent -- "error output" --> LogErr --> Fallback
    GetWF --> DB
    GetWF -- "refresh stale cache" --> IGDB
    SaveWF --> DB
    SaveWF -- "verify game" --> IGDB
    Memory --- DB
    LogErr --> DB
    GA -. "unhandled failure" .-> ErrWF
    GetWF -. "failure" .-> ErrWF
    SaveWF -. "failure" .-> ErrWF
    ErrWF --> DB
    Agent -- "Hebrew reply" --> User
    Fallback -- "Hebrew fallback" --> User
```

| Workflow | Export | Trigger | Nodes |
|---|---|---|---|
| Game Agent | `workflows/game-agent.json` | Chat message | 11 |
| Get User Profile | `workflows/get-user-profile.json` | Called by another workflow | 11 |
| Save User Game | `workflows/save-user-game.json` | Called by another workflow | 6 |
| Game Agent Error Handler | `workflows/game-agent-error-handler.json` | Error trigger | 3 |

The three main workflows set **Game Agent Error Handler** as their error workflow and restrict sub-workflow calls to workflows from the same owner.

---

## Game Agent

**Flow:** `When chat message received` → `Resolve User` → `AI Agent`

| Component | Implementation |
|---|---|
| Language model | Google Gemini `gemini-3.5-flash-lite` |
| Agent limit | Maximum 10 iterations per message |
| Memory | Postgres Chat Memory (table `n8n_chat_histories`) |
| Response language | Hebrew (enforced by the system prompt) |
| Error handling | AI Agent error output → `Log Agent Error` → `Return Error Response` |

### Tools

| Tool | Type | Purpose |
|---|---|---|
| Search IGDB Games | HTTP Request tool | Discovery queries for recommendations. The model writes an IGDB APIcalypse query; up to 10 candidates are returned. |
| Find Game in IGDB | HTTP Request tool | Identifies a specific title. The model supplies only the title; the node escapes it and builds `search "<title>"; fields id, name; limit 10;`. |
| Get User Profile | Workflow tool | Reads the user's library. `user_id` is injected from `Resolve User`, not chosen by the model. |
| Call 'Save User Game' | Workflow tool | Creates or updates a library entry. The model supplies `igdb_game_id`, `status`, `rating`, and `review`; `user_id` is injected from `Resolve User`. |

### User resolution and separation

`Resolve User` is a Set node that assigns a configured `user_id` (a UUID that must exist in the `users` table) and passes through the chat trigger fields, including `sessionId`.

- Both workflow tools read `user_id` from `$('Resolve User')`, so the language model cannot choose or alter the user identity.
- Library data in `user_games` is scoped by `user_id`.
- Chat memory is scoped by the key `<user_id>:<sessionId>`, so each chat session has its own conversation history and history is namespaced per user.

The current implementation resolves **one configured user**. Every chat session maps to that same `user_id`; the user is not derived from the chat session or any login.

### Persistent chat memory

The Postgres Chat Memory node stores conversation messages in `n8n_chat_histories`, keyed by `session_id = <user_id>:<sessionId>`. Conversation context therefore survives across executions and n8n restarts, independently of the game library. The node's default context window is used.

---

## Get User Profile

Returns the user's library enriched with cached game names, refreshing stale cache entries from IGDB in batches.

```mermaid
flowchart LR
    T["Trigger<br/>(user_id)"] --> L["Load User Library"]
    L --> H{"Has Games?"}
    H -- no --> R["Return Profile"]
    H -- yes --> F["Find Games to Refresh"]
    F --> N{"Needs Refresh?"}
    N -- no --> R
    N -- yes --> B["Create Refresh Batches<br/>(500 IDs per batch)"]
    B --> I["Fetch Games from IGDB<br/>(1 request / 350 ms)"]
    I --> A["Aggregate Responses"]
    A --> S["Save Games to Cache<br/>(single bulk UPSERT)"]
    S --> RL["Reload User Library"]
    RL --> R
```

1. **Load User Library** — one query returns a single row: `user_id`, `user_exists` (row present in `users`), `game_count`, and a JSON array `games`. Each game carries `igdb_game_id`, `status`, `rating`, `review`, `game_name`, and `cache_status` (`missing`, `stale` if older than 30 days, or `fresh`).
2. **Find Games to Refresh** — filters games whose cache status is not `fresh`.
3. **Create Refresh Batches** — splits those games into items of at most 500 IDs (IGDB's maximum `limit`).
4. **Fetch Games from IGDB** — one `where id = (...)` request per batch. Request batching sends one request at a time with a 350 ms interval to stay within IGDB rate limits.
5. **Aggregate Responses** — merges all batch responses into one list and fails the execution if any response is not an array.
6. **Save Games to Cache** — a single UPSERT using `jsonb_to_recordset`, updating `name` and `last_synced_at`.
7. **Reload User Library** — re-runs the library query so the returned data reflects the refreshed cache.
8. **Return Profile** — returns `user_id`, `user_exists`, `game_count`, `games`.

---

## Save User Game

Creates or updates one library entry.

```mermaid
flowchart LR
    T["Trigger"] --> C["Check Game Cache"]
    C --> Q{"Is Game Cached?<br/>(fresh)"}
    Q -- yes --> U["Save User Game to DB"]
    Q -- no --> V["Verify Game in IGDB"]
    V --> SC["Save Game to Cache"]
    SC --> U
```

**Inputs:** `user_id`, `igdb_game_id`, `status`, `rating`, `review`.

1. **Check Game Cache** — classifies the game as `missing`, `stale` (30 days), or `fresh`.
2. If not fresh, **Verify Game in IGDB** fetches the game by ID and **Save Game to Cache** upserts it.
3. **Save User Game to DB** upserts on `(user_id, igdb_game_id)`:

| Field | New row | Existing row |
|---|---|---|
| `status` | Provided value, or `unknown` if empty | Kept when the new value is empty or `unknown`; otherwise replaced |
| `rating` | `NULL` when `UNRATED` or empty | Kept when the new value is `NULL`; otherwise replaced |
| `review` | `NULL` when `NO_REVIEW` or empty | Kept when the new value is `NULL` or identical; set if empty; otherwise appended on a new line |

The saved row is returned to the agent, which is instructed not to report success without it.

---

## Error handling

Errors are handled at two levels.

**1. Inline (Game Agent).** The AI Agent node uses *continue (using error output)*. On failure:

- `Log Agent Error` inserts a row into `error_logs` (workflow name, `AI Agent`, execution ID, error message). This node is set to continue on its own failure, so a logging error does not block the reply.
- `Return Error Response` returns a fixed Hebrew message asking the user to try again shortly.

**2. Centralized (Game Agent Error Handler).** Game Agent, Get User Profile, and Save User Game designate this workflow as their error workflow. When an execution fails, the Error Trigger fires, `Format Error` extracts the workflow name, last executed node, execution ID, and error message, and `Save Error Log` inserts them into `error_logs`.

Errors routed to the AI Agent's error output are handled inline and do not trigger the error workflow.

---

## Data model

See [`database/schema.sql`](../database/schema.sql).

```mermaid
erDiagram
    users ||--o{ user_games : "owns (ON DELETE CASCADE)"
    games ||..o{ user_games : "igdb_id = igdb_game_id (no FK)"

    users {
        uuid id PK
        timestamptz created_at
    }
    games {
        bigint igdb_id PK
        text name
        timestamptz last_synced_at
    }
    user_games {
        uuid id PK
        uuid user_id FK
        bigint igdb_game_id
        text status
        smallint rating
        text review
        timestamptz created_at
        timestamptz updated_at
    }
    error_logs {
        bigint id PK
        text workflow_name
        text node_name
        text execution_id
        text error_message
        timestamptz created_at
    }
    n8n_chat_histories {
        int id PK
        varchar session_id
        jsonb message
        timestamptz created_at
    }
```

- `user_games` has a unique constraint on `(user_id, igdb_game_id)`, which is the UPSERT target and also serves per-user lookups. No other secondary indexes exist.
- `status` is limited to `unknown`, `want_to_play`, `playing`, `completed`, `dropped`; `rating` to 1–10.
- `n8n_chat_histories.created_at` is not part of the table n8n creates automatically; it was added manually.

---

## Known limitations

- **Single user.** `Resolve User` holds one configured UUID. All chat sessions share the same library; multi-user resolution is not implemented.
- **`updated_at` is not maintained.** No trigger exists and the UPSERT does not set it, so it holds the insert time.
- **Whole-number ratings.** `rating` is `SMALLINT`; a decimal rating is rounded when stored.
- **Reviews accumulate.** New feedback is appended to the existing review; only exact duplicates are skipped.
- **Unmatched IGDB IDs.** Save User Game has no explicit branch for an ID that IGDB does not return. In Get User Profile, IDs that IGDB does not return remain `missing` and are requested again on each load.
- **`user_exists` is informational.** Get User Profile reports it but does not branch on it; writes for an unknown user fail on the `users` foreign key and are logged by the error handler.
- **Minimal game cache.** Only `igdb_id`, `name`, and `last_synced_at` are cached.
- **Fixed fallback.** The error response is a single static Hebrew message, and the inline log always records the node as `AI Agent`.
- **No memory retention policy.** Chat history rows are never pruned.
- **Error handler has no fallback.** If writing to `error_logs` fails inside the error handler, the error is not recorded elsewhere.

---

## Planned features (not implemented)

- Retrieval-augmented generation (RAG) over game data
- Embeddings for games and user feedback
- Vector search for similarity-based discovery
- A dedicated recommendation engine with scoring
- Multi-user resolution from the chat session or authentication
- Richer cache fields (genres, themes, platforms, release dates)

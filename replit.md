# zig-llm-backend

Zig 0.14 HTTP backend that proxies HPC-AI chat completions (`zai-org/glm-5.1`) and serves a single-page chat frontend.

## Run

Workflow `Start application` runs `zig run main.zig -O ReleaseSafe`.
The server listens on `0.0.0.0:5000`. Required secret: `HPC_AI_API_KEY`.

Optional env knobs: `HPC_AI_LISTEN_HOST`, `HPC_AI_LISTEN_PORT`, `HPC_AI_MAX_REQUEST_BODY`, `HPC_AI_MAX_PROMPT_BYTES`, `HPC_AI_MAX_CONNECTIONS`, `HPC_AI_MAX_REQUESTS_PER_CONNECTION`.

## Files

- `main.zig` — HTTP server, routing, request handlers, session-aware chat with SSE.
- `llm.zig` — Curl-backed HPC-AI client (`complete`, `completeStream`, `completeStreamMessages`). Curl is used as the TLS transport because Zig's std TLS fails against `api.hpc-ai.com`.
- `sessions.zig` — Thread-safe in-memory session store (id, messages, timestamps).
- `index.html` — Production frontend (Hungarian UI), embedded into the binary via `@embedFile`.
- `memory.zig`, `tensor.zig` — unrelated leftovers, not part of the build.

## Endpoints

Frontend-facing:
- `GET /` — serves `index.html`.
- `POST /api/chat` and `POST /api/agent` — body `{message, session_id, agentMode, images?}`. Returns SSE: `data: {"type":"session","session_id":"…"}` then `data: {"type":"content","text":"…"}` chunks. Errors as `data: {"type":"error","message":"…"}`. Images currently ignored.
- `GET /api/sessions` — `{"sessions":[{session_id, preview, count, updated_at}, …]}`, sorted newest first.
- `GET /api/session/:id` — `{"messages":[{role, content}, …]}`, 404 if unknown.
- `DELETE /api/session/:id` — 204 on success, 404 if unknown.

Operational / direct:
- `GET /info` — JSON service description.
- `GET /health` — `ok`.
- `POST /chat` — single-turn JSON `{prompt}` → `{text, model}`.
- `POST /chat/stream` — single-turn SSE: `event: open` → `data: {"text":"…"}` chunks → `data: [DONE]`.

CORS preflight (`OPTIONS`) and `HEAD` are handled for every known route. Unknown methods return 405 with the proper `Allow` header.

## Notes

- Sessions are in-memory only; they reset on restart. The frontend keeps its own metadata in localStorage and gracefully falls back when a saved id is gone.
- Session ids are 32-char lowercase hex generated from `std.crypto.random`.
- The full conversation history is replayed to the model on every turn so the assistant has memory.
- `agentMode` is accepted but currently routes through the same handler as `/api/chat` (no tool use yet).

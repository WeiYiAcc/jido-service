# jido_service

Standalone Jido service: a conversation control plane over HTTP + MCP. No Phoenix, no
LiveView, no assets, no UI of any kind. It is a plain `Plug.Router` behind Bandit.

## Why this is its own repository

The service and its client (the iii worker `WeiYiAcc/iii-jido-worker`) share exactly one
thing: the HTTP surface described in [`openapi.yaml`](./openapi.yaml). Everything else
differs — runtime (BEAM daemon vs a Node child process that starts and stops with the iii
engine), dependency tree (`mix` vs `npm`), and consumers (`/api/*` is used by the worker
while `/mcp` is a generic MCP endpoint any MCP client can call).

Keeping them in one repository meant either two CI pipelines in one place or running both
sides on every change, and it hid the fact that the worker is only one client of a service.
So: service here, client there, contract in this file's sibling `openapi.yaml`.

Consumers:

- iii worker `jido` (`WeiYiAcc/iii-jido-worker`) — maps iii functions onto `/api/*`.
- Any MCP client — `/mcp` serves the four memory tools (see `lib/jido_service/mcp/server.ex`).

## What is where

| Path | Role |
| --- | --- |
| `lib/jido_service/coding_agent.ex` | `use Jido.AI.Agent`: the conversation container. Session and Thread are Jido's, not ours; its ReAct loop is not used to run turns. |
| `lib/jido_service/harness_session.ex` | Execution channel: one `Jido.Harness.Session` per conversation (`start` / `send_message` / `await`), cached while live and seeded from the Thread after a restart. |
| `lib/jido_service/router.ex` | Plug routes. One turn = lock the conversation → append the user message → run the harness turn → append the assistant message and the tool/usage observations → save the agent. |
| `lib/jido_service/memory/` | Ash resources on SQLite for long-term memory. |
| `lib/jido_service/mcp/server.ex` | ArborMCP server exposing memory as four tools. |
| `lib/jido_service/tool_sources/` | Optional tool sources (memory, MCP, runner). The agent does not mount them: the backend CLI does its own file and command work. |
| `priv/repo/migrations/` | Ash schema. Apply with `mix ash.migrate`. |

## Endpoints

| Method | Path | Purpose |
| --- | --- | --- |
| GET | `/api/health` | Liveness |
| POST | `/api/memory/remember` | Append one memory line |
| POST | `/api/memory/recall` | Read recent memories, optional substring filter |
| POST | `/api/runner/run` | Run one conversation turn |
| GET | `/api/conversation/:key` | Audit a persisted conversation |
| ALL | `/mcp` | MCP streamable HTTP (memory tools) |

Request and response shapes: `openapi.yaml`. Field names there are the contract; adding
fields is fine, renaming or dropping one is a breaking change.

## Running

```sh
mix deps.get
mix ash.migrate
mix run --no-halt            # listens on 4801
```

The listen port and the backend CLI are set in `config/`. Runtime state lives in `data/`
(agent records in `data/jido_agents/`, memory DB `data/jido_service_memory.sqlite3`) and is
git-ignored: it holds conversation transcripts.

Environment used on the build machine here (Nix-provided toolchain):

```sh
PATH=$HOME/.nix-profile/bin:$HOME/.local/share/mise/shims:$PATH \
ELIXIR_ERL_OPTIONS=+fnu LIBRARY_PATH=/usr/lib64:/lib64 CPATH=/usr/include \
  mix compile
```

## Three traps worth knowing before editing this code

1. **Saving needs an explicit revision.** `Jido.Persistence.save_agent/3` defaults
   `revision` to 0 and rejects a record whose revision does not advance, so a
   load-modify-save must use `load_agent_with_revision/4` and then
   `save_agent(..., revision: rev + 1, expected_revision: rev)`. Without it every turn
   after the first fails with `{:error, :conflict}` and the transcript silently stops
   growing while the reply still looks fine.

2. **`thread.entries` is a list.** `Jido.Thread` declares `entries: Joi.list(...)`, so count
   it with `length/1`, not `map_size/1`.

3. **Banners belong to the bridge, and nothing downstream should scrub them.** An earlier
   revision filtered a seven-entry prefix blocklist
   (`New version available:`, `Warning: Model metadata for`, ...) out of every reply; it was
   removed as the wrong layer and an incomplete one. pi-acp builds the startup prelude in
   `newSession`, publishes it in the structured slot
   `session/new -> _meta.piAcp.startupInfo`, and *also* unconditionally emits the same string
   as an `agent_message_chunk` (`session.announce()`), which `Jido.Harness` maps to
   `output_text_delta` and hence into `output`. A line blocklist can only drop the lines it
   names: with `quietStartup: false` the prelude is multi-line markdown (`pi vX`, `---`,
   `## Context`, `## Skills`, the update notice) and most of it passes straight through. Two
   knobs remove it at the source; both are scoped to the service and need no code:
   - `quietStartup: true` in `~/.pi/agent/settings.json` or `<workspace>/.pi/settings.json`
     (`getMergedSettings/1` deep-merges the two) reduces the prelude to the update notice.
   - `PI_SKIP_VERSION_CHECK=1` in the service environment (`isUpdateCheckEnabled/0`, present
     from pi-acp 0.0.36) skips the per-session `npm view` entirely, so no notice is built and
     nothing is announced at all.
   Upgrading pi until `installed >= latest` also nulls the notice (`compareSemver` guard in
   `buildUpdateNotice/1`), but the check still spawns `npm view` on every `session/new`.

4. **A live session must be owned by the application, not by a request.** `HarnessSession`
   caches conversation → session in a named ETS table. A table created lazily inside a
   Bandit request process dies with that request, so every turn found no cached session,
   started a new one, and resumed it — which is trap 5. The table is created in
   `Application.start/2` for that reason; do not move it back into the request path.

5. **Never resume a harness session with `provider_session_id`.** It looks like the cheap way
   to survive a restart, and it restores context — but pi replays every earlier assistant
   message into the next turn's output. Measured on a three-turn conversation: `ok`, then
   `ok4271`, then `ok42714271`; after a restart `ok42714271ok4271`. A cold start therefore
   starts a fresh session and plays the Thread transcript as one throwaway seeding turn
   (`HarnessSession.seed/4`). The sidecar keeps `last_provider_session_id` for auditing only.


## A backend is a session, not a model

`pi`, `codex` and `claude` are agent runtimes with their own tool loop, so they are driven
through `Jido.Harness.Session` (`start` / `send_message` / `await`), not through
`Jido.AI.InferenceClient`. That behaviour is a single model-call surface (24 callbacks
including image, video, OCR and transcribe): funneling an agent through it forced the whole
Thread to be flattened into one prompt on every turn and dropped tool calls, usage and
thinking on the way back. The earlier adapter (`inference_client_cli.ex`) is gone.

What each layer owns now:

- **Harness session** — runs the turn and holds provider-side context while it is warm
  (`~/.cache/jido_harness/session/<id>` journals the events).
- **Jido Thread** — the durable record. `Projection.append/4` stores the user and assistant
  messages; `Projection.observe/5` stores `tool_call`, `tool_result`, `usage`, `file_change`
  and `plan_updated` as observations, which stay in the Thread but outside prompts.
- **`HarnessSession`** — maps a conversation key to its live session and seeds a fresh one
  from the Thread when the service restarted or the backend changed.

Switching `runner` therefore keeps the conversation: the next session is seeded with the
Thread transcript. The response carries `turn_id`, `provider_session_id`, `usage`,
`tool_calls` and `events` alongside the old fields (see `openapi.yaml`).

One turn at a time per conversation: overlapping requests get `409` rather than queueing,
because two turns would race on the same revision and the same session.

### Each backend needs its ACP bridge on `PATH`

`Jido.Harness` reaches a CLI through an ACP bridge and spawns that bridge as a bare
executable found with `System.find_executable/1` — not through `npx`. When the bridge is
missing, the run fails after about five seconds with `status: :failed`, reason
`"codex: ACP process failed"` and an empty `stderr`, which names nothing useful. Install the
bridge globally so it lands on the service's `PATH`:

```sh
npm i -g @agentclientprotocol/codex-acp@2.10.0   # provides `codex-acp`
npm i -g pi-acp@0.0.36                           # provides `pi-acp`; >=0.0.36 honours PI_SKIP_VERSION_CHECK
```

`codex` resolves its provider from `~/.codex/config.toml` unless `CODEX_HOME` points
somewhere else; the run machine sets `CODEX_HOME=~/.codex-magpie` so codex does not inherit
the developer's own provider (and its session hooks). codex-acp also emits
`Warning: Model metadata for group/adaptive not found. Defaulting to fallback` as its own
`agent_message_chunk`, so it lands in `output`. That line is a real signal -- codex is running
a fallback metadata profile -- and the fix is to declare that model metadata on the codex
side, not to filter the text.

`claude` has no bridge on the run machine yet, so `runner: "claude"` is not usable there
(the CLI itself answers, but its configured model `group/swe-2` is rejected as
`unrecognized_model`).

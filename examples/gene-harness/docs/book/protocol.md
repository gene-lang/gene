# Records and wire contracts

This chapter looks up the contracts a Harness exposes: the durable records a conversation leaves, the call a model provider receives and answers, the browser client's HTTP and WebSocket API, and how a request or round is retried and recovered. After it you can read a transcript or event stream, write a provider or client against the right shape, and tell which retries are safe.

It lists names and shapes. Behavior lives in the owning chapters: [Turns and rounds](turns.md), [Writing a response](responses.md), [Architecture and lifetimes](architecture.md), [The browser client](web_client.md) and [Providers](providers.md).

## Durable records

Every conversation is an append-only event stream. The canonical vocabulary, versions and payload validators are in [event_catalog.gene](../../src/storage/event_catalog.gene); a record whose name is not in the catalog is refused. An ignorable record may be dropped by a reader without losing meaning.

| Record | Written when | Key fields |
| --- | --- | --- |
| `turn/start` | a turn begins | `turn`, `round`, `initiator`, `task_turns`, `task_root`, `continuation_mode` |
| `turn/request` | the next request is prepared | `turn`, `round`, `full`, `settled`, optional `for_turn`, `combine` (`replace` or `append`) |
| `turn/response` | the model's text is read | `turn`, `round`, `text`, `blobs`, optional `reply_hint` |
| `turn/patch` | a patch result exists | `turn`, `round`, `text`, `result` |
| `turn/end` | a turn is sealed, once per started turn | `turn`, `reason`, `synthetic`, `result_line`, `evidence`, `stage` (on error) |
| `reply` | progress or final reply text | `text`, `final`, `round`, `turn`, optional `audio_reply` (at most 2 KiB) and final-only `reply_card_ids` |
| `model/request` | before a provider call | `call`, `turn`, `round`, `purpose`, `provider`, `prepared` |
| `model/result` | after each provider attempt | `call`, `attempt`, `outcome`, `final`, `timing_ms`, `output`, `usage`, `error` |
| `question/asked`, `question/answered` | a batch opens or closes | `key`, `state` (the batch) |
| `round/state`, `session/state` | receipts and session metadata change | `key`, `state` |
| `command` | an operator command runs | `key`, `state` (the receipt) |
| `history/summary` | compaction summarizes old rounds | `key`, `state` |
| `card/state`, `card/action` | a card is defined, updated or acted on | `key`, `state` |
| `delegation/state` | a child session changes state | `key`, `state` |
| `feature/record` | a plugin stores a feature record | `key`, `state` |
| `plugin/state` | a plugin's managed state changes | `plugin`, `state_version`, `state` |
| `composition/changed` | a plugin entry changes | `entry`, `operation`, `previous_digest`, `new_digest`, `revision`, `session`, `turn` |
| `lifecycle` | host and session lifecycle notes | `text` |
| `console` (ignorable) | printed output | `text`, `late`, `turn` |
| `trace` (ignorable) | diagnostics | `text` |
| `decision` (ignorable) | a quick decision ran | `use`, `status`, `latency_ms`; never the judged state |

Records carry `^type`, a per-stream sequence, and a payload the catalog validates. The loop allocates numeric session turns and records exactly one `turn/end` for each started turn. A plugin observes records by subscribing to `DurableRecord` and filtering by name, and adds its own record types with the `event_types` registry ([Plugins](plugins.md)).

`turn/end` `reason` is the outcome kind (`done`, `continue`, `questions`, `suspend`), `error`, `cancelled`, or `interrupted` (a synthetic end that recovery writes for a turn the process left open). `result_line` is a short summary built from the turn's results, never from the response's prose, and `evidence` holds the outcome kind, patched files, first error line and a digest of the code's outputs; check-ins read both ([Decisions](decisions.md)).

## Record order within a turn

The loop owns every protocol record. For one turn:

```text
request/prepare hook -> turn/request (full and settled next item)
turn/start -> prompt rows -> history/compact policy
  summary call, if needed: prepare -> model/request -> send -> model/result
prepare -> model/request -> send -> model/result
turn/response -> split, patch (turn/patch), evaluate, Outcome -> turn/end
```

- `turn/request` describes the receiving turn's input, not the whole provider context. `model/request` and `model/result` record the actual prepared input and each transport attempt.
- The transcript holds the complete operator record. History holds only model-facing messages; console output never enters it.
- Output bodies over 16 KiB keep bounded head and tail text in the record; the whole body lives in the content-addressed store and `recall` returns it ([Turns and rounds](turns.md#history-and-recall)).
- Before a patch touches a file, `turn/response` durably records the affected file list, so recovery can report a possibly partial application and remove leftover staging files.

## Round receipt

A round's receipt, saved as `round/state`, is the authority for admission, cancellation and recovery.

| Field | Meaning |
| --- | --- |
| `id` | `round-<16 hex>-<sequence>` |
| `request_id`, `submission_seq`, `digest` | The client's request identity, the per-session sequence and a content digest |
| `state` | `running`, `waiting`, `paused`, `done`, `failed`, `cancelled`, `interrupted`, or `recovery_required` |
| `initiator`, `initiator_kind` | Who admitted it (operator, `triggers:...`, a channel, a delegation) |
| `selection` | The provider, model, effort and non-secret transport identity frozen at admission |
| `request`, `prompt`, `media` | The first request and its attachments |
| `turn_count`, `last_turn`, `effective_limits` | Progress and the turn budget in force |
| `task_root`, `task_turns_base`, `continuation_mode`, `continued_from` | Links across continuation rounds; mode is `manual`, `automatic` or `checked` |
| `accepted_at`, `deadline_ms` | Admission time; non-operator rounds also carry a deadline |

A client treats `done`, `failed`, `cancelled`, `interrupted`, `recovery_required` and `paused` as terminal for the round it submitted ([contract.gene](../../src/web/contract.gene)). A paused round may be continued, which admits a linked successor round.

## The model call

A provider is a `providers` registry row. The loop calls it in two steps per logical call:

```gene
(selected/row/prepare
  {^purpose "turn" ^session session ^round round ^turn turn ^budget budget ^config config
   ^messages messages ^settings settings ^selection selection ^max_tokens max_tokens})
# -> an immutable value: the model-visible request, with no credentials
(selected/row/send prepared)
# -> {^text "..." ^usage {...}} or {^^timeout}
```

| Step | Contract |
| --- | --- |
| `prepare` | Receives the call map above and returns plain data. That exact frozen value is recorded as `model/request` (flushed before transport) and passed to `send`. Authentication and transport details may be added in `send`; model-visible content may not. |
| `send` | One transport attempt. Returns `{^text}` with optional `^usage`, or `{^^timeout}`. Raises `ProviderError` for failures. Credentials resolve here and never reach `prepare`. |
| `messages` | System text, history and the new request. Media is expanded before `prepare`, and images that cannot be recorded are summarized by inventory. |

`purpose` is `turn` for ordinary calls and `history/summary` for a compaction summary. Large strings in the prepared value are stored as content-addressed blobs, so unchanged history shares blobs across calls; literal maps that resemble blob references are escaped.

Each logical call has one call id and one `model/result` per attempt, with `outcome` `ok`, `error`, `timeout`, `cancelled` or `interrupted` (written by recovery). The loop retries one reported timeout (two attempts); after the second, the round fails with `<provider> model provider request exceeded N s (2 attempts). Send a continuation message or increase provider_timeout_ms.` The successful main result is linked from `turn/response`. A returned `text` that is not a string fails the turn with `<provider> provider returned invalid text content`.

> **Why:** recording the prepared value, not the transport request, lets a reader reproduce what the model saw without storing a secret.

Row fields, selection, effort and the catalog are in [Providers](providers.md). A row missing a required callback is rejected with `a provider row needs name, doc, configure, prepare and send`.

## Questions and recovery

A question batch is durable: `question/asked` opens it, `question/answered` closes it. Submission is final, and the round resumes with a new turn whose request carries `[N.answers]` ([Writing a response](responses.md#ask-questions)).

- Re-sending the same answers is accepted and never resumes the round twice. Conflicting answers are rejected. A retry is compared with the digest of the reply as submitted, before any validator or round admission runs, so it succeeds even after the session moved on.
- Finalizing a batch records the intended round action with it: answers and dismissal continue the round, Cancel cancels it. If the process stops between finalizing and updating the round, recovery applies exactly that action once. A recorded continuation resumes with the recorded request, a recorded cancellation cancels without a model call, and a batch with no recorded action is interrupted.
- Cancelling a round cancels its pending questions.

## Retry and recovery rules

| Situation | Behavior |
| --- | --- |
| Same `request_id` and `submission_seq` sent again | Returns the first receipt; no second round |
| Same identity, different content | Fails: `submission identity has different content` |
| Stale submission sequence | Fails: `unexpected submission sequence` |
| A workspace action receipt that is not retained | `410 receipt_expired`; the action's outcome may be unknown |
| Round receipts | The last 128 per session are retained |
| Round or turn running when the process stops | `round/state` becomes `interrupted` on recovery; each model call without a final result gets a final `model/result` with outcome `interrupted` |
| Operator command running when the host stops | Terminal receipt `interrupted` |
| Patch begun when the process stops | Reported as possibly partial; staging siblings are removed |
| Paused round continued twice | The second call returns the successor already admitted |

CLI mutations are never replayed automatically after a lost response; the client looks up the receipt by request id (`GET .../requests/REQUEST`) or sequence, then decides. `turn/end` finalization is idempotent across the loop, the controller and cold recovery. An error before model dispatch writes a failed `turn/end` with its stage and no invented model call.

## Authentication and request rules

The browser client talks to the host at `http://127.0.0.1:PORT`. The protocol version is `9`, and API paths start with `/api/v9`.

| Rule | Detail |
| --- | --- |
| Host header | Must equal the local authority the host printed; otherwise `403 forbidden` |
| Origin | If present it must match; every non-GET request needs a matching `Origin` |
| Exchange | `POST /api/v9/auth/exchange` with `{token}` sets a cookie (`gene_harness_session_<port>`, `HttpOnly; SameSite=Strict`, one-year `Max-Age`) and returns `{csrf}` |
| Cookie | Authenticates every other route except those marked public below |
| CSRF | Every non-GET request carries the value as `x-csrf-token` |
| Stopping | A non-GET request while the host stops fails with code `stopped` |
| Limits | Body 16 MiB; prompt text 64 KiB; on the event stream, session id and client id at most 128 bytes each |

Errors are JSON `{code, message}`:

| Code | Status |
| --- | --- |
| `unauthorized` | 401 |
| `forbidden` | 403 |
| `not_found` | 404 |
| `receipt_expired` | 410 |
| `too_large` | 413 |
| `busy`, `session_busy`, `revision_conflict`, `submission_conflict`, `mode_open`, `mode_closed`, `voice_claim_lost` | 409 |
| `unavailable`, `recovery_required` | 503 |
| `invalid_request`, any other code | 400 |
| an unhandled failure | 500 `internal_error` (details only in the server log) |

## Session and round routes

All paths are under `/api/v9`. `ID` is a session id.

| Method and path | Purpose |
| --- | --- |
| `GET /connection` | Public: workspace, protocol, epoch, endpoint. No credentials |
| `POST /auth/exchange` | Public: owner token for cookie and CSRF |
| `POST /auth/reset` | Replace the owner token; revoke every credential and close streams |
| `POST /control` | `{action: stop \| restart, session?, confirm?}`; may answer `confirmation_required` |
| `GET /status?session=ID` | Host status, CSRF value, components rendered for that session |
| `GET /events?session=ID&client_id=C` | Upgrade to the WebSocket stream |
| `GET /sessions` | Index query: `kind`, `status`, `attention`, `q`, `trigger`, `since`, `until`, `after` |
| `POST /sessions` | Create (`201`); `{title}` |
| `PATCH /sessions/ID` | Rename or pin, with `revision` |
| `DELETE /sessions/ID` | Delete with its children, with `revision` and optional `memory` (`"keep"`, the default, or `"forget"`); refused while work or questions are pending. The response adds `memory: {choice, learned, forgotten}` ([Memory](memory.md)) |
| `POST /sessions/ID/open` | Acknowledge attention |
| `GET /sessions/ID/snapshot` | Transcript state; `after`, `before`, `console` parameters |
| `POST /sessions/ID/rounds` | Admit input (`202`): `request_id`, `submission_seq`, `text`, optional `model_settings`, `media`, `card`, `literal` |
| `GET /sessions/ID/rounds/ROUND` | Idempotent round receipt |
| `POST /sessions/ID/rounds/ROUND/continue` | Continue a paused round: `mode` is `manual` (default), `automatic` or `checked` |
| `POST /sessions/ID/rounds/ROUND/cancel`, `POST /sessions/ID/cancel` | Cancel a round (the second takes `{round_id}`) |
| `POST /sessions/ID/answers` | `{batch_id, answers}` or `{batch_id, dismiss: true}` |
| `POST /sessions/ID/commands` | Slash command: `text`, optional `request_id`, `submission_seq`, `card` |
| `GET /sessions/ID/commands`, `.../commands/COMMAND` | Next command sequence; one command receipt |
| `POST /sessions/ID/commands/COMMAND/cancel` | Cancel an operator command |
| `GET /sessions/ID/requests/REQUEST?kind=round\|command` | Look up a retained receipt by client request id |
| `POST /sessions/ID/mode/input`, `.../mode/leave` | Send input to, or leave, the open input mode (`instance`, `input_id`, `text`) |
| `POST /sessions/ID/cards/CARD/actions`, `GET /sessions/ID/card-actions/INPUT` | Run a card action; look up its receipt |
| `POST /sessions/ID/delegations/recovery`, `POST /sessions/ID/delegations/CHILD/cancel` | Recover children of a round (`round_id`, `action`); cancel one child (`admission`) |
| `GET`, `POST /sessions/ID/voice`, `POST .../voice/latency`, `GET .../voice/latency` | Voice claim, state and timing |
| `POST /sessions/ID/slack`, `GET /sessions/ID/slack-thread` | Share a conversation to Slack |

A round submission with `literal: true` skips slash-command parsing; voice `input` must be literal. `model_settings` (`{provider, model, effort?}`; `{}` clears a session pin) is saved before admission resolves it, and a refused submission does not save it.

## Workspace, model and feature routes

| Method and path | Purpose |
| --- | --- |
| `GET`, `POST /appearance`, `GET /appearance/preview` | This cookie's appearance: saved, rendered values, stylesheet |
| `GET`, `POST /workspace/settings` | Workspace settings with an expected revision ([Settings](settings.md)) |
| `GET /search/sessions?q=&limit=` | Search conversations; `q` at most 256 bytes |
| `GET /logs` | Host log tail (`source=host`, `cursor`, `lines`, `max_bytes`), secrets redacted ([Logging](logging.md)) |
| `GET`, `POST /media` | Upload limits; upload a base64 file (`201`) |
| `GET /media/ID` | A stored attachment |
| `GET`, `POST /notifications`, `GET /notifications/ID`, `POST /notifications/ack`, `/clear`, `/action` | Inbox: list, publish, detail, mark opened, clear, resolve an action ([Notifications](notifications.md)) |
| `GET /plugins`, `GET /plugins/history`, `POST /plugins/revert`, `/inspect`, `/history/pin` | Plugin catalog, history and repair; `/plugins/plans/validate` and `/apply` plus `/plugins/jobs/ID` for reviewed changes |
| `POST /ui/render`, `/ui/settings`, `/ui/actions`; `GET /ui/actions/INPUT`; `POST /ui/actions/INPUT/cancel` | Render a workspace component, configure the layout, submit and track a workspace action ([Web components](web_components.md)) |
| `GET /ui/open`, `GET /ui/image` | Resolve a named link; read a workspace image under a sandbox policy |
| `GET /models`, `POST /models/refresh` (202), `GET`, `POST /models/settings`, `POST /models/default`, `POST /models/preview`, `POST /models/connect` (202), `GET`, `DELETE /models/login?id=`, `GET`, `POST /models/accounts` | The Models contribution: catalog, discovery, shared configuration, default, sign-in attempts and accounts ([Providers](providers.md)). Saves take `expected_digest`; a stale write returns 409 |
| `/channels/...` | Channel setup and delivery ([Channels](channels.md)) |
| `GET /voice/status`, `GET /voice` | Speech engine catalog; the audio WebSocket (subprotocol `gene-harness-voice.1`) |
| `/p/<owner>/...` | Routes an active plugin contributes with the `http_routes` registry (`kind "owner"`); owner cookie and CSRF apply |
| `/callback/<owner>/...` | A plugin route with `kind "callback"`: no owner cookie, the plugin verifies the caller ([Plugins](plugins.md)) |

Outside the API prefix, `GET /` serves the page, `GET /plugins` and `GET /models` the standalone pages, `GET /ui/default` the recovery page, and `GET /auth/callback` finishes an OAuth sign-in with its own one-shot state rather than the owner cookie.

## The event stream

`GET /api/v9/events?session=ID` upgrades to a WebSocket. Only a same-origin socket with a current credential is accepted. An empty `session` watches workspace messages only. Every frame is JSON:

```text
{"protocol": 9, "epoch": "...", "sequence": "17", "type": "turn", "session": "ID", "data": {...}}
```

| Field | Meaning |
| --- | --- |
| `protocol` | `9`; a mismatch stops interaction and asks for a reload |
| `epoch` | Host process identity; changes on restart |
| `sequence` | Decimal text, per connection, increasing by one |
| `type`, `session` | The message type; empty `session` is a workspace message, otherwise only viewers of that session receive it |
| `data` | The message body |

A gap in `sequence`, a dropped frame or a closed socket invalidates the stream: the client reconnects and fetches a fresh snapshot. A peer may send `{"type": "appearance_report", "saved": {...}, "rendered": {...}}` after applying appearance.

| Type | Data |
| --- | --- |
| `status` | Workspace, provider and model, commands, components, render freshness (`status_session`, `status_revision`, `status_sequence`) |
| `models/catalog` | A `catalog_revision`; fetch `GET /models` on change |
| `appearance_changed`, `appearance_request` | Reread the cookie; POST the fields the server asks for |
| `session/list`, `session/deleted`, `attention` | Session index, deleted session, sessions needing attention |
| `snapshot` | Metadata, records, receipts, questions, `next_submission_seq`, `next_command_seq`, `mode` |
| `round/state`, `turn`, `reply`, `questions`, `command` | Receipt changes and records as they are written; live records merge by id with the next snapshot |
| `card`, `delegation` | A card's public record and change (`defined`, `updated`, `enabled`, `stale`, `progress`); a child session's state |
| `console` | Live printed output with turn or command owner and a late flag; not replayed from snapshots |
| `mode/state` | The current input mode or nil, with a reason |
| `ui/state`, `ui/action`, `settings/changed`, `keyboard/changed` | Layout, view tokens and workspace action receipts; settings and shortcut changes |
| `notifications/state`, `notifications/progress` | Inbox revision and watermarks; transient progress, never replayed |
| `voice/state`, `client/request` | Voice claim state; a request addressed to one browser tab |
| `ready` | Initial delivery is complete |
| `stopped`, `restarted` | The host stops or restarts; the reconnected process announces `restarted` |
| `error` | `{code, message}` |

Session records carry durable ids, `round_id` and session-wide turn numbers. A final snapshot supersedes provisional command output without dropping the command's live output. Decimal sequence and revision values are sent as text where the contract requires it.

A command record whose command read a page carries `view` with the page's `kind`:

| `view.kind` | Meaning |
| --- | --- |
| `gene` | Gene source; rendered as code |
| `markdown` | A Markdown document; rendered as a document |
| `json` | JSON text; rendered highlighted and re-indented |
| `text` | Plain text, including a page whose extension is unknown |
| `directory` | A folder listing |
| `binary` | A binary or non-text file |

`kind` is a hint, not a parser promise: a page the 400-line cap truncated keeps its kind and is only highlighted, never parsed. `text` is also the hint for an unknown extension, where the client runs the detector over the page text instead.

A final reply with attachments carries `reply_card_ids` in display order. A live `reply` frame includes the corresponding public card descriptors in `data.reply_cards`. A snapshot includes one current descriptor per referenced ID in its top-level `reply_cards` list, even when the card's original transcript block falls outside the page.

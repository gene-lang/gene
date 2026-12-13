# Commands, shell and REPL

This chapter covers operator input: slash commands such as `/run`, `/sh` and `/view`, and the persistent Shell and REPL input modes. After it you can run Gene or a process from the operator's side of a session, know how results are shown and why they never reach the model, cancel work, and add a command or an input mode from a plugin.

Operator input is not a model turn. A model's response code calls registered functions directly; commands belong to the person at the keyboard (or the CLI). Their output and results are stored in the session's operator transcript as command receipts, with a command id such as `c3`.

## Commands at a glance

| Command | Does | Owner |
| --- | --- | --- |
| `/help [command]` | list commands, or show one command's usage | `core_commands` |
| `/run <Gene code>` | evaluate Gene once | `core_commands` |
| `/view <path>[:from-to]` | show a file or directory | `core_commands` |
| `/sh [command]` | run one process, or open Shell mode | `shell` |
| `/repl` | open a persistent Gene REPL | `repl` |
| `/model`, `/effort` | show or change the session's model and effort | Models |
| `/theme [light\|dark\|name]`, `/cancel`, `/stop`, `/restart` | appearance and host control | host |

`(discover "topic" ^kind "commands")` returns usage, owner and doc references from response code. Disabling a plugin removes its commands: disabling `core_commands` removes `/help`, `/run` and `/view`; disabling `shell` removes `/sh` and Shell mode; the host-owned commands always remain. See [Theming](theming.md) for `/theme` and [Settings](settings.md) for the model commands' settings.

## Command syntax

A message that starts with `/` is a command: the first word names it and the rest of the text is passed unparsed as `raw`.

```text
/run (+ 1 2)
/view src/main.gene:10-60
//literal text that starts with a slash
```

- `//` sends the text after the first slash to the model as an ordinary prompt: `//run it` sends `/run it`.
- An unknown name fails with `unknown command /rnu; try /run`, suggesting the closest name.
- While an input mode is open, a model prompt is refused with `Leave the input mode before sending a model prompt.` (`mode_open`).
- Each admitted command gets an id (`c1`, `c2`, ...) and a durable receipt with `status` (`running`, `done`, `failed`, `cancelled`, `interrupted`), `display`, `output` (printed text), optional `exit`, and `attached`. The newest 128 receipts of a session are kept.
- A command that raises shows `line <n>: <message>` as its display and status `failed`.
- A command is not replayed after a restart: a running receipt becomes `interrupted` with `Command interrupted by host restart; it was not replayed.`

## Run Gene with /run

`/run` evaluates Gene once, in a fresh environment, with the workspace bindings of assistant code:

```text
/run ($println "checking") (+ 20 22)
/run (discover "triggers")
/run ($fs/read_text "package.gene")
```

- The environment has `workspace`, `manager`, `session`, `discover`, `doc`, every active plugin function, `Outcome`, `append_prompt` and the standard library. Plugin changes made by the code are applied after the evaluation, as for a turn.
- `(recall "id")` reads the session's history as a model turn does: `/run (recall "6.attachment.plugin_src")` returns an attachment from turn 6 of this session, and registered `recall_sources` prefixes work too. An id the session does not keep fails with `unknown or expired recall id <id>`. `/repl` recalls the same way. `attachment` has no blocks to read here; use `recall` for an earlier one.
- Printed text streams into the receipt's `output` while the code runs. The `display` holds the value of the last form, preceded by any `append_prompt` items rendered with their labels; they do not start a model turn.
- `/run` does not keep bindings: each invocation is separate. Use the REPL for state.
- Delegation functions need a model turn and fail here with `round_required` ([Sub-agents](delegation.md)).

> **Why:** `/run` uses the same evaluator and function set as response code, so a snippet that works in `/run` works in a response and the other way round.

## View files with /view

`/view <path>[:from-to]` shows up to 400 lines of a workspace-relative file, or lists a directory.

```text
/view src/main.gene          # first 400 lines
/view src/main.gene:120-180  # lines 120 to 180
/view src                    # directory listing
```

An absolute path or one with `..` fails with `view needs a workspace-relative path`; an empty or reversed range fails with `invalid line range`. A binary file shows its size. `/view` is the only built-in command whose result is attached to the model: the next user prompt carries a pointer `user viewed <path>`, not the content.

## Keep activity out of the model prompt

`/run`, `/sh` and the REPL and Shell modes return their result with `^!attached`: the display, output and value stay in the operator transcript and are never added to the next model request. Only a result with `^^attached` (such as `/view`) adds a pointer item to the next prompt.

```gene
(CommandResult ^display "42" ^!attached)         # shown to the operator only
(CommandResult ^display text ^^attached)          # a pointer joins the next model prompt
```

The transcript shows the input once as the user's message and the output and value as one plain monospace block from the agent; neither the command nor its diagnostic id is repeated in that block. The receipt keeps the first 16 KiB of `output` inline and the full output, up to 1 MiB, in a stored body.

> **Watch out:** the model cannot see what `/run` or the shell printed. To use a result, say so in the next prompt, or write it to a file and name the file.

## One-shot shell with /sh

`/sh <command>` runs one process in the workspace root and streams its output:

```text
/sh git status --short
/sh ls src | wc -l
```

- The process runs as `$SHELL -c <command>` (`/bin/sh` when `SHELL` is unset), with stdout and stderr merged. The result's status is `done` for exit 0 and `failed` otherwise, with the exit code in `exit`.
- Output is capped at 1 MiB.
- The run is bounded by the `response_budget` timeout (600000 ms by default); cancellation or the deadline stops the process.

## Shell mode

A bare `/sh` opens Shell mode for the session. Every following input is a shell command until you leave with `exit`, `quit`, `:exit` or `:quit`, or the browser's Leave Shell control.

```text
/sh
cd src
export MODE=fast
./run.sh
exit
```

- One non-interactive `/bin/sh -s` process serves the session, so the working directory, variables, exports and functions persist between inputs. Each input runs with empty standard input and no terminal emulation.
- A nonzero exit status marks that input `failed` but keeps the shell. A command that exits the shell ends the process: the display ends with `Shell exited; the next input starts a fresh shell.`
- Output per input is capped at 1 MiB; a truncated display ends with `[output truncated at 1 MiB]`.
- Stop and an input deadline reset the process; the next input starts a fresh one in the workspace root.
- State is not restored after a host restart.
- The browser shows Run while the mode is idle and Stop while an input executes.

## REPL mode

`/repl` opens a persistent Gene environment for the session; leave with `exit`, `quit`, `:exit` or `:quit`. `/repl` takes no arguments (`/repl takes no arguments.`).

```text
/repl
(var total 0)
(set total (+ total 5))
total            # 5
(create_trigger {^id "t" ^kind "heartbeat" ^every_ms 60000 ^request "Beat."})
exit
```

- Definitions and variables persist between inputs. Syntax that is not complete yet waits for more lines; empty input is ignored.
- The environment is the same as `/run`'s. The names `workspace`, `manager` and `session` are bound once, so an input may shadow them. `discover` and `doc` read the plugin composition current for each input, and plugin functions resolve to the current activation on every call; a function whose plugin was removed fails with `Plugin function <name> is no longer available.`
- Printed text streams between the input and the result. Imports follow the normal package boundaries.
- Each input is bounded by the session's `response_budget`. A cancelled or expired input ends cancelled or failed, and the definitions bound before it stay usable.
- Durable data belongs in plugin state (`PluginHost` records), not in REPL variables, which are lost when the mode closes.

## The mode lifecycle

A mode belongs to one session; a session has at most one open mode (`This session already has an input mode.`) and one running input (`An input is already running.`).

- **Open:** a command returns `(CommandResult ^display "…" ^!attached ^mode "sh")`; the host enters the named mode.
- **Input:** each input has an id of at most 128 bytes. Repeating an admitted id with the same text returns the earlier receipt without running it again; the same id with other text fails with `Input identity has different content.` (`submission_conflict`).
- **Classify:** the mode's `classify` function labels each input `"input"`, `"leave"`, `"incomplete"` or `"ignored"`.
- **Close:** a mode closes on leaving, session unload or deletion, plugin disable or replacement, host shutdown, and when no viewer has been connected for 60 seconds while no input is running. A running input is cancelled first. State is not restored afterwards.
- **Cancel and deadlines:** a cancelled input or one that exceeds its deadline ends `cancelled` or `failed`; a mode with `reset_on_interrupt` (Shell) also resets its process.

A session with a running command or mode input is not unloaded as idle.

## From the command line

The CLI sends the same commands to the running host and waits for the receipt:

```text
gene-harness --session s-1 run '(+ 1 2)'
gene-harness --session s-1 run --file script.gene
gene-harness --session s-1 sh 'git status --short'
gene-harness --session s-1 view src/main.gene
gene-harness --session s-1 command /help run
gene-harness --session s-1 send 'A literal prompt, even if it starts with /'
gene-harness --session s-1 wait --command c4
gene-harness --session s-1 cancel --command c4
```

- `--no-wait` returns the receipt immediately; `receipt --command ID` and `wait --command ID` address command receipts, `receipt --request-id ID --kind command` finds a retained submission.
- `--request-id ID --sequence N` retries the same submission: the same text and sequence return the earlier receipt, other content fails with `Command request identity has different content.` A wrong sequence fails with `Unexpected command sequence; refresh or look up the previous receipt.`
- There is no interactive REPL loop in the CLI; use `run` for independent evaluations.
- Exiting or interrupting a client never cancels work on the host.

## Add a command from a plugin

Contribute a row to the `commands` registry. The callback receives a `CommandContext` and returns a `CommandResult` (from the plugin API) or a plain value used as `display`.

```gene
(host .PluginHost:contribute "commands"
  {^name "greet" ^usage "/greet [name]" ^doc "Say hello."
   ^tags ["commands" "demo"] ^^raw_input
   ^run (fn [ctx]
     (ctx/output "working…\n")
     (let who (if (== ctx/raw "") "world" else ctx/raw))
     (CommandResult ^display $"hello ${who}" ^!attached))})
```

| `CommandContext` field | Meaning |
| --- | --- |
| `session` | the session id |
| `raw` | the text after the command name |
| `id` | the command receipt id |
| `output` | call it with text to stream printed output into the receipt |
| `snapshot` | public composition data |

| `CommandResult` field | Meaning |
| --- | --- |
| `display` | the text shown |
| `status` | `"done"` (default), `"failed"`, ... |
| `exit` | an exit code shown with the receipt |
| `attached` | `true` adds a pointer item to the next model prompt |
| `view` | structured view data for the browser |
| `mode` | open this input mode |

A command row needs `name`, `doc` and `run` (`a command row requires name doc run`). The names `sh`, `repl`, `help`, `run`, `view`, `cancel`, `stop`, `restart` and `theme` are reserved for their owners. Commands run under the session's `response_budget` limits (timeout 600000 ms, 1024 MB). Row mechanics are in [Registries](registries.md) and [Plugins](plugins.md).

## Add an input mode from a plugin

An input mode is a command that opens a mode plus an `input_modes` row that handles every input after it:

```gene
(host .PluginHost:contribute "input_modes"
  {^name "calc" ^label "Calc" ^hint "Calc · exit to leave"
   ^submit_label "Eval" ^prompt "expression"
   ^classify (fn [text : Str]
     (if (== ($str/trim text) "exit") "leave" else "input"))
   ^run (fn [ctx] (CommandResult ^display ($to_str (calc ctx/raw)) ^!attached))
   ^close (fn [session reason] nil)})
(host .PluginHost:contribute "commands"
  {^name "calc" ^usage "/calc" ^doc "Open the calculator." ^^raw_input
   ^run (fn [ctx] (CommandResult ^display "Calc open." ^!attached ^mode "calc"))})
```

- A row needs a non-empty `name`, `label`, `hint`, `submit_label` and `prompt`, and callable `classify`, `run` and `close` (`an input mode needs a callable close`). `reset_on_interrupt` (Bool) closes the mode's resources after a cancelled or crashed input.
- `close` receives the session and the reason (`left`, `shutdown`, `withdrawn`, `viewers_left`, `interrupted`, ...) and must release the mode's resources. A failing close is logged as `mode/cleanup_failed` and the mode still ends.
- Keep the mode's state in the plugin's activation memory, keyed by session.
- The built-in `shell` and `repl` modes use the host's `OperatorHost` facade (`classify`, `input`, `close`, `retain_mode`), which accepts only those two modes (`This input mode belongs to its shell or REPL plugin.`); other plugins implement their own callbacks.
- A mode row replaced or withdrawn closes the open modes that used it.

## Security notes

- Operator commands run with the workspace's full authority: `/run` evaluates arbitrary Gene with the host objects, and `/sh` and Shell mode run arbitrary processes as the host's user with no sandbox. Only people who may administer the workspace should have operator access.
- `send` in the CLI submits literal model text even when it starts with `/`; `//` does the same in the browser.
- Time and memory are bounded by `response_budget`; `/sh` output is bounded at 1 MiB. Neither limit is a security boundary.
- Prefer Gene functions and tools over `/sh` when they exist, and disable `shell` or `repl` (`gene-harness disable shell`) in a workspace that should not offer them.

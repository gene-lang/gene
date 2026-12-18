# Experimental Gene WASI command and single-workspace Harness

`tools/build_wasi.gene` builds the Gene VM as a Preview 1 core command, then
packages it with the official command adapter as a Preview 2 component.
This experiment is separate from `nimble wasm` and the Emscripten playground.

Two artifacts are built:

- `gene-wasi.wasm`: the smaller VM command with `eval` and `run`.
- `gene-harness.wasm`: one persistent, scripted Gene Harness workspace. It
  embeds the Harness sources, the reduced scripted profile, the required
  dependency closure and a deterministic fixture in the `.wasm` itself. No
  checkout, native Gene install, launcher, supervisor, sidecar files or custom
  Wasmtime host is needed at runtime. The manager, web UI, browser execution
  and live providers are not part of this milestone.

## Build and check

From the repository root, use a native `bin/gene`, Nim 2.4.2, wasi-sdk,
`wasm-tools` 1.240.0, and stock Wasmtime 38.0.3. Download
`wasi_snapshot_preview1.command.wasm` from the
[Wasmtime v38.0.3 release](https://github.com/bytecodealliance/wasmtime/releases/tag/v38.0.3).
The driver verifies the adapter's SHA-256. Set `WASM_TOOLS` or `WASMTIME`
for tools not on `PATH`. The publisher needs the build tools; users need
only Wasmtime and the component.

The small probe passed with wasi-sdk clang 20.1.8. For the full VM, that
compiler spent over ten minutes in WebAssembly control-flow lowering before
the run was stopped. Set `WASI_CLANG` to a newer Clang if needed. The full
build passed with Clang 23 using the SDK sysroot and linker; the downloaded
component ran outside the checkout. No Emscripten runtime is needed.

```sh
# Existing standalone VM command (plus the small probe).
bin/gene run tools/build_wasi.gene --probe "$WASI_SDK" "$COMMAND_ADAPTER"
bin/gene run tools/build_wasi.gene "$WASI_SDK" "$COMMAND_ADAPTER"

# Single-file scripted Harness.
bin/gene run tools/build_wasi.gene --harness "$WASI_SDK" "$COMMAND_ADAPTER"
bin/gene run tools/test_wasi_harness.gene \
  build/wasi/gene-harness.wasm /path/to/wasmtime
```

The build emits logs, component WIT and a SHA-256 manifest
(`gene-harness.json` or `gene-wasi.json`) alongside the component. The portable
deliverable is the top-level `.wasm` (`build/wasi/gene-harness.wasm` for the
Harness), not `.core.wasm` or `.cwasm`.

## Run the scripted Harness with stock Wasmtime

```sh
mkdir -p tmp/harness-workspace
wasmtime run --dir tmp/harness-workspace::/workspace build/wasi/gene-harness.wasm --workspace /workspace
# Optional explicit stale-owner recovery:
wasmtime run --dir tmp/harness-workspace::/workspace build/wasi/gene-harness.wasm --workspace /workspace --recover-owner
```

Protocol: JSON objects, one per line, on standard input and standard output.
Diagnostics and host logs go to standard error. The process opens one real
Harness runtime for the workspace and stays alive until `quit`, `stop`, or EOF
on standard input. The first line is a `ready` event. Supported operations are:

- `create_session` (`session`, optional `title`), `list_sessions`
- `submit` (`session`, `request_id`, optional `sequence`, `text`)
- `wait` (`session`, optional `round`): returns the final `receipt` and the
  ordered `events` transcript
- `cancel` (`session`, optional `round`): requests cooperative cancellation
- `receipt` (`session`, optional `round`), `transcript` (`session`), `events`
- `quit`/`stop`: orderly shutdown, flush and ownership release

Every response uses `{"kind":"response","id":...,"ok":true|false,...}`.
Ordered transcript records are emitted as `{"kind":"event",...}` lines with
their stream `seq`; the same records are returned in `wait` and `transcript`.
A fresh workspace creates the `default` session and a
`.gene-harness/config.gene` whose `response_budget` is
`{^timeout_ms 5000 ^max_memory_mb 1024}`. Edit that value to configure the
budget. A runaway response is stopped by Gene's execution budget; the
workspace remains usable.

The embedded fixture is deterministic and belongs to activation memory. Its
responses are: evaluate Gene code and write `eval-result.txt` with `42` plus a
final reply; an infinite loop for cancellation/budget checks; two normal final
replies. A restart resets the scripted provider index to the first response
while recovering durable session state.

## Embedded bundle and provenance

The publisher embeds every required `.gene` source and `package.gene` manifest
for `gene/harness`, `genex/cordis`, `genex/documents` and
`gene/reference` under read-only virtual roots (`/__gene__/...`). The entry
module is `src/wasi/main.gene`. At startup the runtime reads manifests without
touching a checkout, constructs the captured package graph, registers the
embedded sources with the VM and captures `$pkg/application` provenance in the
standard format (`format`, `runtime_digest`, `host_inputs` with package source
digests and dependency aliases) before loading modules.

The reduced profile keeps the real kernel, event store, session manager,
round controller, evaluator, commands and initiators/outcome extensions. It
imports only `provider_scripted` and the real scripted provider; feature
services that require native tools, network, UI or live providers (models,
decisions, media, voice, cards, notifications, operator, computer, manager,
web) are omitted. It bypasses the shell launcher and supervisor without
replacing those real components.

## Workspace ownership and storage decisions

- `$fs/try_lock` under WASI uses a fail-closed ownership marker: atomic
  `O_CREAT|O_EXCL` creation of `.gene-harness/lock` containing
  `gene-wasi-lock-v1\n<random token>` and a file sync. A second writer,
  including one after a crash, is refused. An orderly close removes the marker
  only when its token still matches. Startup never takes over a stale marker.
- Explicit recovery is `--recover-owner` (or `recover_workspace_lock` in
  Gene). It removes only a recognised WASI marker and the owner record, and
  must be used only after confirming the previous process stopped. A native
  POSIX lock file has no WASI marker and is refused; a WASI marker makes the
  rebuilt native `$fs/try_lock` refuse the workspace, so native and WASI
  writers are never mixed. A missing or malformed owner record does not
  bypass the marker.
- File contents are synced with the real WASI `fd_sync` and published with an
  atomic rename of `CURRENT`; state is reloaded and verified on restart.
- **Permission blocker:** stock Wasmtime's Preview 1 adapter returns `ENOSYS`
  for `chmod`. The runtime reports this explicitly on standard error and does
  not claim guest-enforced owner-only modes. The preopened workspace
  directory and the exclusive ownership marker are the trust boundary.
  Before treating guest-created file modes as a security boundary, add a
  storage design that can enforce them (direct Preview 2 filesystem
  bindings/permissions or a host-side ownership/permission check).
- **Durability blocker:** the same adapter returns `EBADF` for directory
  `fsync`. The runtime reports this explicitly and uses file fsync plus
  atomic `CURRENT` replacement. Process-crash recovery is tested, but rename
  durability across a host/kernel crash is not guaranteed with stock Preview
  1 WASI. Before advertising power-loss durability, add a directory-sync
  capable filesystem binding (Preview 2) or a host-side sync strategy.
- The store's native in-process publication lock is not compiled on WASI.
  This path opens storage only after acquiring the single-workspace ownership
  marker, so one Harness writer is already enforced; using these stores from
  multiple unsynchronised writers is not a supported WASI mode.

## Acceptance checks run

`tools/test_wasi_harness.gene` copies the component to a temporary directory
outside the checkout and runs stock Wasmtime without any native Gene, launcher
or sidecar files. It verifies:

1. a fresh scripted round evaluates Gene code, writes the result, and produces
   the receipt and ordered transcript;
2. quit and restart recover the session and continue it;
3. cancellation is cooperative, the receipt reports cancellation, and the
   workspace remains usable;
4. a CPU-bound evaluation hits Gene's configurable execution budget, is
   recorded in the transcript, and the workspace remains usable;
5. a second owner is refused, forced termination leaves the marker,
   automatic takeover is refused, and explicit recovery resumes the workspace;
6. a native/unrecognised lock marker is refused by WASI and by recovery.

## Remaining scope

The manager (which starts and supervises multiple workspace processes),
browser execution, the web UI, live providers, stored plugin modules
(`$runtime/load_sandboxed`) and explicit Preview 2 networking/file-system
permissions remain outside this milestone.

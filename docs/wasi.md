# Experimental Gene WASI command

`tools/build_wasi.gene` builds the Gene VM as a Preview 1 core command, then
packages it with the official command adapter as a Preview 2 component.
This experiment is separate from `nimble wasm` and the Emscripten playground.
It does not yet bundle or run Gene Harness.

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
bin/gene run tools/build_wasi.gene --probe "$WASI_SDK" "$COMMAND_ADAPTER"
bin/gene run tools/build_wasi.gene "$WASI_SDK" "$COMMAND_ADAPTER"
mkdir -p build/wasi/smoke-workspace
bin/gene run tools/test_wasi.gene build/wasi/gene-wasi.wasm build/wasi/smoke-workspace
```

The test directory must initially be empty. The build emits logs, component
WIT and a SHA-256 manifest (`gene-wasi.json`) alongside the component. The
portable deliverable is `gene-wasi.wasm`, not `gene-wasi.core.wasm` or `.cwasm`.

## Run with stock Wasmtime

```sh
wasmtime run gene-wasi.wasm eval '(+ 20 22)'
wasmtime run --dir ./project::/workspace gene-wasi.wasm run /workspace/main.gene arg
```

The `run` command loads a file from a preopened directory and passes arguments
to `main`. It can resolve local imports, but does not acquire external packages
or restore a native application snapshot. Do not grant directories or
capabilities a program does not need.

## Harness is not yet qualified

The Harness launcher, captured package graph, reduced service profile and
stdin scheduler integration still need work. Preview 2 does not supply native
`flock`. On macOS the command adapter supported exclusive creation, file sync
and rename but returned `EBADF` for directory sync and `ENOSYS` for `chmod`.
The Gene component reproduced the blockers: `$fs/try_lock` rejected the
non-POSIX host, and `$store/fs/open` failed applying owner-only permissions.
Do not silently downgrade those guarantees to make a demo pass. The web UI
and live providers also need explicit Preview 2 networking bindings and grants.

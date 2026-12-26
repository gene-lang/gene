# Benchmarks

## Native buffer exchange

Run `bin/gene run benchmarks/native_buffers.gene` from the repository root.
The driver stages the [C fixture](fixtures/native_buffers/probe.c) with
the runtime's current header under `build/native-buffers` and installs it
locally under `build/native-buffers-installed`. Use a release host and a C
compiler. The fixture targets macOS arm64 and Linux amd64.

Both paths toggle the first byte. The dynamic FFI call updates a prebuilt
mutable C byte buffer. The managed module calls `copy_bytes` into reusable
scratch storage and returns a new immutable value with `new_bytes`. The
driver checks the returned contents outside the timed loop. These timings
include the Gene loop, calls and data movement. They exclude setup, numeric
conversion, GPU work and model execution.

For an end-to-end CPU measurement, first [build the LibTorch adapter](../src/genex/torch/README.md).
From `src/genex/torch`, run `gene run examples/bench_exchange.gene`.
It predicts nonnegative F32 inputs through two one-dimensional identity
layers with a hidden ReLU. Each timed call includes packing, inference
and output conversion. Model creation and checking the scores are untimed.
Both benchmarks warm up, double the call count until a sample takes at
least 25 ms, and report five sample durations and the median µs per call.

## Other benchmarks

Build the host in portable release mode with `nimble build`. Check
`bin/gene --version`; `nimble debug` is for debugging, not performance baselines.

The scripts in `benchmarks/scripts/`, `nimble perf`, and `nimble transpile_perf`
use Nim's incremental compilation with caches under `build/nimcache/`. Keep
the cache and the output binary for fast repeated runs. For independent
builds, give each build its own `--nimcache` and output path. Set `GENE_EXE`
to run `nimble transpile_perf` against an existing host.

## Interpreter, JIT and asm

`bin/gene run benchmarks/fib_asm.gene` times `fib(24)` by plain recursion as an
interpreted `fn ^!jit`, as an `fn ^^jit`, and as an `asm` function, on arm64
and x86-64. The table gives the median of five samples, the time per recursive call,
and the speedup over the interpreter.

## Gene reader vs Nim reader

```sh
bin/gene run benchmarks/reader.gene
GENE_BENCH_SAMPLES=7 bin/gene run benchmarks/reader.gene
GENE_VM_JIT=0 bin/gene run benchmarks/reader.gene
```

`benchmarks/reader.gene` compares `genex/reader` against the Nim builtin
`$parse/read_all` on the same binary across four inputs: small
(`examples/style_guide.gene`, ~6 KB), typical (`src/genex/reader/src/reader.gene`,
~51 KB), large real source (`examples/cordis/src/runtime.gene`, ~173 KB), and a
large synthetic workload of 50,000 varied forms (~1.3 MB). Before timing, it
checks that `read_all` and `read_tokens` match `$parse/read_all` on every form.
Each operation warms up, doubles its batch size until one batch takes at least
200 ms (`GENE_BENCH_TARGET_MS` overrides that threshold), and reports the median
and min..max of five samples (`GENE_BENCH_SAMPLES`), throughput in MB/s, and
ratios against the Nim reader, with `lex` timed separately from `read_tokens`.

Fairness differences reported beside the numbers: the Nim reader also records
source locations and wraps its result in a `Stream` (a separate `nim -> List`
row drains that `Stream` into a `List`), whereas `genex/reader` skips source
locations on success, returns a `List` directly, and caches repeated equal atoms
within one read.

## Matched VM operations

```sh
bin/gene run benchmarks/ops.gene 1000000
GENE_BENCH_SAMPLES=5 bin/gene run benchmarks/run_ops.gene tmp/ops-comparison 1000000 path/to/before-gene path/to/after-gene
```

`ops.gene` retains the typed counter/empty-loop control and adds matched
scalar, `Any`, nominal, optional and union calls, typed Float stores, and a
stdlib call against the same native bound locally. Pairs receive identical
values and use identical loop bodies. Branching helpers avoid the precompiled
identity/arithmetic shortcuts. Results are checked, and each operation warms
before timing. The existing identity-call control now uses Float arguments
on both sides.

`run_ops.gene` alternates fresh executable processes, excludes round zero,
checks results and row sets, and records source/binary hashes, source state,
raw output, gross and empty-loop-subtracted distributions. Use sufficiently
many iterations for the millisecond clock and finish builds before timing.
The net values locate operation costs; compare gross and application times
as well. `ops.gene ITERATIONS json` exposes its structured worker output.

`bin/gene run benchmarks/ops_stores.gene` is a short diagnostic using the same
untyped/typed counter and Float-store loops at ten million iterations. Use it
to investigate dispatch changes; the full paired runner remains the acceptance
measurement.

## Boundary costs by size

```sh
bin/gene run benchmarks/boundaries.gene
```

`boundaries.gene` times what crosses a function or container boundary at 100
and 10,000 items: returns, accessors, stores, a push followed by a return,
pushes to a typed node's body, and a `(List Int)` parameter. It also times
field reads and writes, a range loop against `repeat`, and scalar-annotated
calls against their untyped versions. Deep container boundaries follow: a
`(List Row)` and a `(Map Str Row)` parameter checked again and again (the
first check walks the container and the rest answer from its proof, which a
store retires), a `(List Any)` parameter, and a fresh record list checked on
every call as the walk's reference. A row is the kernel's name, the
iterations of the batch kept, its milliseconds, and nanoseconds per iteration
with the loop included. Each batch is repeated with four times the iterations
until it runs for 100 ms, because the clock ticks in milliseconds. Compare two
binaries by alternating runs and taking per-row medians.

## Gene / Python kernels

```sh
bin/gene run benchmarks/run_kernels.gene tmp/kernels bin/gene "$(command -v python3)" [path/to/baseline-gene]
```

`kernels/kernels.gene` and `kernels/kernels.py` hold the same small kernels
with the same iteration counts: a recursive call, loops, list and map work,
field access, record construction, a send, a closure, string interpolation,
and the boundary kernels (an accessor returning 10,000 records, a store of
them, a `(List Int)` parameter, a field write, a typed call). The runner
alternates fresh processes, drops one warmup round, checks that each kernel's
result never changes, and writes `raw.tsv`, `provenance.tsv` and `report.md`.
Each ratio in the report is the median of the per-round ratios. The times are
whole milliseconds, so a Python time under about 20 ms carries a few percent
of rounding. With a baseline binary the size-dependent kernels can take a
minute per round on it.

The path kernels use a prebuilt map containing a list of maps. `path_read_2M`
reads `row/field` with `row` bound to `data/child/0` before timing.
`path_nested_read_2M` traverses `data/child/0/field` on every iteration,
equivalent to Python's `data["child"][0]["field"]`. Both sum the values.
`path_nested_write_2M` writes the loop index through the same nested path
and returns the final value. All three timings include the loop.

## General-purpose Gene / Python comparison

```sh
bin/gene run benchmarks/run_general.gene tmp/general-comparison bin/gene "$(command -v python3)"
bin/gene test benchmarks/general_spec.gene
```

The Gene runner compares six matching standard-library workloads: integer
computation, closure dispatch, record processing, text indexing, JSON round
trips, and event replay. It verifies results across languages, alternates fresh
processes, excludes warmup and calibration, and writes raw results, provenance,
`summary.json`, and `report.md`. See [the workload contract](general/README.md)
for timing boundaries, parameters, and interpretation.

The closure workload calls its closures directly. Higher-order helpers that
invoke closures through `applyCall` do not take the direct-call path.

## Repeatable core measurements

```sh
nim c --ic:on -d:release --path:src --hints:off \
  --nimcache:build/nimcache/bench-core -o:tmp/bench_core benchmarks/bench_core.nim
bin/gene run benchmarks/run.gene tmp/perf-run tmp/bench_core
```

The output directory must be new. The Gene runner records the executable
digest, compiled-in Nim command/options, Git revision/worktree state, platform,
C compiler, raw stdout/stderr and per-row samples. Round zero is excluded;
five measured rounds follow (`GENE_BENCH_SAMPLES=3..100` overrides that count).
`GENE_BENCH_MACHINE` can label the CPU/machine used. Medians, ranges and p95
are in `summary.json`; process wall time is recorded separately from the
benchmark loop time. Checksums, row sets and iteration counts must stay stable.
Generated-C failures now fail the benchmark process instead of printing a
warning and returning success. Missing external C compilers are explicit skips.
Run the distribution regression specs with `bin/gene test benchmarks/runner_spec.gene`.

Pass multiple independently built executables to alternate their execution
order across rounds. Use separate fresh Nim cache directories for independent
rebuilds; repeated runs of one executable do not measure build-to-build noise.
Run benchmarks while no compiler or other assessment workload is active.
Keep commands and machine metadata with each baseline in
`benchmarks/baselines/`, which stays local (git ignores it); do not infer an
optimization from a single run.

The core controls include an empty chunk, a constant chunk and matched
untyped/F64 function bodies. Per-iteration costs include entering/exiting
`run` and result handling. A four-argument builtin addition is not an empty
chunk and cannot be subtracted as an exact entry-cost estimate.

`retained_nim_bytes_delta` records the allocator's net occupied-memory change,
not peak RSS or proof of a leak. Compile a separate run with `-d:nimAllocStats`
for allocation counts; `allocations=-1` means unavailable. Compare timing with
equally instrumented builds. The dedicated pipeline harness adds demand and
cleanup measurements. Application sampling profiles must rank P1 work before
microbenchmark changes are selected; the harness replay selection and a
Miclone meshing pass are the initial application targets.

For the native service path, `bin/gene run --snapshot examples/gene-harness/probes/performance.gene
tmp/harness-profile 100` runs real service/turn/patch work against a deterministic
provider and asserts that every patch was applied. Use a new workspace each run.
Harness history requires captured host inputs, so the probe must run with
`--snapshot`; the Harness package includes `probes/**` for that reason.
Workload version 2 uses the supported scripted profile and checks completed
round receipts and exact file contents. It is not directly comparable with the
October 4 callback-based capture; compare runtime binaries on the same current
probe. Scripted response preparation and service startup are outside its timer.
The native numeric workload lives in the standalone Miclone repository
(`../miclone` beside this checkout): `gene run worldgen --repeat-seconds 10`
there executes the server's real generation code.
Miclone's client mesher runs in V8; profile its `tools/mesh_bench.mjs`
separately when considering web-backend work, and do not attribute its timings
to the native VM.

For a reproducible uninstrumented service comparison, build both CLIs first,
then run (from the repository root):

```sh
GENE_BENCH_SAMPLES=3 bin/gene run benchmarks/run_harness.gene tmp/harness-comparison path/to/before-gene path/to/after-gene
```

`GENE_BENCH_TURNS` selects 1–10000 turns (default 100). Use 200 to exercise
receipt retention beyond 128 entries. Compare both binaries against the same
Harness source and turn count; the runner records and checks that count.

The runner alternates binary order, excludes one warmup per binary, and uses a
fresh workspace for every 100-turn run. It preserves raw output, executable
hashes, version/build information, source diff, result checksums, service timing
and whole-process timing distributions. Snapshot capture and startup fall in
the whole-process time only. Keep builds and profiling out of the
measurement window. The workspaces stay under the output directory for inspection;
`benchmarks/baselines/README.md` (local) says what each baseline keeps.

On macOS, `sample PID 10 1 -mayDie -file REPORT` captures native stacks.
`bin/gene run benchmarks/summarize_sample.gene REPORT` accounts for main-thread
samples without counting recursive frames repeatedly. The categorization uses
recognized ancestors and leaves inlined/unknown work unattributed; inspect the
raw stacks too. Run its accounting regression with
`bin/gene test benchmarks/profile_spec.gene`.

Run the recursive Fibonacci benchmark with:

```bash
benchmarks/scripts/bench_fib       # defaults to fib(28)
benchmarks/scripts/bench_fib 28
benchmarks/scripts/bench_fib_typed 30
benchmarks/scripts/bench_fib_aot_c 30
```

Run the call burst benchmark with:

```bash
benchmarks/scripts/bench_call_burst             # defaults to 10000 x 1000 calls
benchmarks/scripts/bench_call_burst 1000 100
```

The current implementation has a bytecode VM but not the old native compiler
mode, so `GENE_BENCH_MODE` currently supports only `vm`. The benchmark compiles
the Gene source once and times VM execution.

The first five cases of the call burst call very small functions from a
program's top level. The JIT compiles neither, so they measure the interpreter.
The cases "in a loop" call functions and messages, with Ints and instances,
from a loop inside a function, which the JIT compiles whole. Their times include
the loop, which `empty loop` measures alone. Each case prints the `mode` it ran
in; `GENE_VM_JIT=0` gives the interpreter's times for all of them.

`bench_fib_aot_c` measures the experimental C backend separately. It emits C for
a fixed-representation typed function, compiles that C with the host compiler,
and times the resulting binary. This is useful as an AOT/JIT target signal; it
does not exercise runtime VM dispatch into native code.

On macOS, the AOT scripts use `tools/with_c_sdk` to probe the selected C compiler.
If the default SDK cannot link a trivial program, they select the newest installed
SDK that can. An explicit `SDKROOT` is preserved. This also covers the separate C
link step, which cannot inherit an SDK chosen internally by Nim's `config.nims`.

For that, use `examples/native/bench_fib.sh`, which builds the same function as
a loadable AOT library and calls it from Gene through the `aot/load` boundary.
It reports both halves of the trade: compiled fib runs far ahead of the VM once
the call tree is inside compiled code, while a single boundary crossing costs
more than a plain VM call.

## Fibonacci

The benchmarked Gene program is:

```gene
(var fib (fn [n]
  (if (< n 2)
    n
    else (+ (fib (- n 1)) (fib (- n 2))))))
(fib 28)
```

`fib(28)` performs 1028457 naive recursive `fib` calls and returns `317811`.

The default benchmark annotates the recursive function as `Int -> Int`, so
typed call-boundary and recursive dispatch fast paths are visible in perf runs.
Pass `24` for the shorter historical 150049-call sample.

## Call Burst

The call burst benchmark compiles each source unit once, then measures tight
bursts of zero-arg, one-arg, four-arg, typed one-arg `Int -> Int`, and typed
four-arg `Int` function calls inside a `while` loop.

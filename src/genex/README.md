# Genex optional libraries

[tensor](tensor/README.md) implements small dense F32 tensors in Gene.
[torch](torch/README.md) runs two-layer inference with LibTorch on macOS
CPU or Apple GPU. Its [XOR example](torch/examples/xor.gene) trains in
Gene and needs no native build. The [numerical pilot](torch/RECOMMENDATIONS.md)
records the results and recommendations.

Pure Gene packages also live here. [reader](reader/README.md) implements the
Gene lexer and reader in Gene itself. [tzdb](tzdb/README.md) carries pinned IANA
zone resources and uses the standard `gene/temporal` arithmetic and TZif
reader; it does not need the native-library build task below.

[archive](archive/README.md) is a separate experimental PKG-2 zlib codec
package with gzip I/O adapters and ZIP extraction.

[audio](audio/README.md) provides in-memory PCM/WAV codecs and bounded,
length-framed subprocess I/O for platform speech and audio adapters.

[tls](tls/README.md) is an experimental PKG-2 OpenSSL adapter for direct
native-service TLS; its HTTP listener integration is pending.

[raster](raster/README.md) supplies deterministic CPU painting through a
bounded native worker, with Gene build tooling. It uses Cairo coverage,
project-owned linear-light brushes/compositing and fixed libpng encoding.

Build the SDL2/OpenGL and WebSocket libraries from the repository root:

```sh
nimble genex
```

Requires `bin/gene` (build with `nimble speedy`), Python 3, a C compiler,
pkg-config, SDL2, SDL2_ttf, and libcurl with WebSocket support. On macOS:

```sh
brew install sdl2 sdl2_ttf curl pkg-config
```

The build locates Homebrew curl automatically. For other SDK locations, use
`python3 src/genex/tools/build.py --pkg-config-path PATH`; the option is repeatable.
`GENE_EXE` and `CC` override the Gene and C compilers.

On macOS the native build driver probes `CC` before building. If its default
SDK cannot link, it selects the newest compatible SDK installed alongside
the active Xcode/Command Line Tools SDK and passes `SDKROOT` to every build
step. An explicit `SDKROOT` is always preserved. This also applies when
running an individual package's `tools/build.py` directly.

Libraries are written to `src/genex/sdl2/build/` and
`src/genex/websocket/build/`. See [SDL2](sdl2/README.md) and
[WebSocket](websocket/README.md) for their APIs and tests.

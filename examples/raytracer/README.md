# Ray tracer

Six spheres over a checkered floor, with a point light, shadows, highlights and
up to five mirror bounces per ray, in Gene and in six other languages.

![The picture](picture.png)

| File | What it is |
| --- | --- |
| [raytracer.gene](raytracer.gene) | The ray tracer, with a `Vec` type whose messages add, scale and so on. |
| [raytracer_fast.gene](raytracer_fast.gene) | The same one in the style the JIT compiles: every vector is three variables. |
| [scene.gene](scene.gene) | The scene, the `Vec` and `Sphere` types, timing, and writing the file. |
| [others](others) | C, Java, JavaScript, Lua, Python and Ruby versions, built like `raytracer.gene`. |
| [bench.gene](bench.gene) | Runs them all and compares. |

From the repository root:

```sh
bin/gene run examples/raytracer/raytracer_fast.gene 640 360 1 picture.ppm
bin/gene run examples/raytracer/bench.gene
```

The arguments are the width, the height, how many times to render, and the file
to write. `bench.gene` takes a width and a height, and leaves out a language
that is not installed.

## Results

640 × 360 on an Apple M4 Pro, macOS: the median time of a frame, without
startup.

| | Time | Against C |
| --- | ---: | ---: |
| C (clang 21, `-O2`) | 9.3 ms | 1.0× |
| Java 25 | 12.4 ms | 1.3× |
| JavaScript (Bun 1.4) | 17.3 ms | 1.9× |
| JavaScript (Node 25) | 44 ms | 4.7× |
| **Gene, numbers only (JIT)** | **195 ms** | **21×** |
| Ruby 2.6 | 1,900 ms | 203× |
| Lua 5.4 | 2,096 ms | 224× |
| Python 3.9 | 3,772 ms | 404× |
| **Gene** | **9,496 ms** | **1,017×** |

The programs write files with the same bytes, which `bench.gene` checks, so they
do the same work. They use only operations whose result IEEE 754 fixes: `+`,
`-`, `*`, `/`, square root and floor.

## Reading them

- The two Gene rows are different programs. `raytracer.gene` is the one to
  compare with the other languages, which also make an object for each vector.
  The JIT does not compile code that makes instances, so it is interpreted.
- In `raytracer_fast.gene`, tracing the rays takes about 40 ms of the 195. The
  rest is the interpreted loop that writes the pixels: compiled code cannot
  write to a `Buffer`.
- The messages of `Vec` have no type annotations, like the methods in the other
  dynamic languages. With them `raytracer.gene` takes about 12 seconds, as each
  call checks its argument and result.
- Lua's time is that of the processor, as its library has no finer clock than
  a second for the time that passes. With one thread the two are nearly equal.
- Python and Ruby are the versions that come with macOS. Newer ones are faster.

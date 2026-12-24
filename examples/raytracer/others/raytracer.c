// The ray tracer of ../README.md in C.
//   clang -O2 -ffp-contract=off raytracer.c -lm && ./a.out WIDTH HEIGHT RUNS OUT.ppm
// Fused multiply-adds are off because they round differently.
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

typedef struct { double x, y, z; } Vec;
typedef struct { Vec center; double radius; Vec color; double mirror; } Sphere;

static Vec add(Vec a, Vec b) { return (Vec){a.x + b.x, a.y + b.y, a.z + b.z}; }
static Vec sub(Vec a, Vec b) { return (Vec){a.x - b.x, a.y - b.y, a.z - b.z}; }
static Vec scale(Vec a, double k) { return (Vec){a.x * k, a.y * k, a.z * k}; }
static double dot(Vec a, Vec b) { return a.x * b.x + a.y * b.y + a.z * b.z; }
static Vec unit(Vec a) { return scale(a, 1.0 / sqrt(dot(a, a))); }

static const double NEAR = 0.0001, FAR = 1e30;
static const int BOUNCES = 5;
static const Vec EYE = {0.0, 1.4, -5.0}, LIGHT = {-4.0, 6.0, -4.0};
static const Sphere SPHERES[] = {
    {{0.0, 1.0, 0.0}, 1.0, {0.9, 0.9, 0.9}, 0.8},
    {{-2.1, 0.7, 0.4}, 0.7, {0.9, 0.2, 0.15}, 0.2},
    {{2.0, 0.8, 0.5}, 0.8, {0.15, 0.35, 0.9}, 0.3},
    {{-0.8, 0.35, -1.6}, 0.35, {0.95, 0.75, 0.1}, 0.1},
    {{0.9, 0.3, -1.7}, 0.3, {0.2, 0.8, 0.3}, 0.1},
    {{0.4, 2.6, 2.5}, 0.9, {0.7, 0.3, 0.8}, 0.4},
};
static const int COUNT = sizeof SPHERES / sizeof SPHERES[0];

// The distance along the ray to the sphere, or FAR.
static double hit(const Sphere *s, Vec from, Vec along) {
  Vec offset = sub(from, s->center);
  double b = dot(offset, along);
  double inside = b * b - (dot(offset, offset) - s->radius * s->radius);
  if (inside <= 0.0) return FAR;
  double root = sqrt(inside);
  if (-b - root > NEAR) return -b - root;
  if (-b + root > NEAR) return -b + root;
  return FAR;
}

static Vec trace(Vec from, Vec along) {
  Vec color = {0.0, 0.0, 0.0};
  double weight = 1.0;
  for (int bounce = 0; bounce < BOUNCES; bounce++) {
    double nearest = FAR;
    const Sphere *found = NULL;
    for (int i = 0; i < COUNT; i++) {
      double t = hit(&SPHERES[i], from, along);
      if (t < nearest) { nearest = t; found = &SPHERES[i]; }
    }
    if (along.y < 0.0) {
      double t = -from.y / along.y;
      if (t > NEAR && t < nearest) { nearest = t; found = NULL; }
    }
    if (nearest == FAR) {
      double k = 0.5 * (along.y + 1.0);
      Vec sky = add(scale((Vec){1.0, 1.0, 1.0}, 1.0 - k), scale((Vec){0.35, 0.55, 0.95}, k));
      return add(color, scale(sky, weight));
    }
    Vec point = add(from, scale(along, nearest));
    Vec normal = {0.0, 1.0, 0.0};
    Vec base = {0.85, 0.85, 0.85};
    double mirror = 0.15;
    if (found) {
      normal = scale(sub(point, found->center), 1.0 / found->radius);
      base = found->color;
      mirror = found->mirror;
    } else {
      double cell = floor(point.x) + floor(point.z);
      if (cell - 2.0 * floor(cell / 2.0) != 0.0) base = (Vec){0.2, 0.2, 0.2};
    }
    Vec start = add(point, scale(normal, NEAR));
    Vec to_light = sub(LIGHT, start);
    double distance = sqrt(dot(to_light, to_light));
    to_light = scale(to_light, 1.0 / distance);
    double facing = dot(normal, to_light);
    double shade = 0.1, shine = 0.0;
    if (facing > 0.0) {
      int lit = 1;
      for (int i = 0; i < COUNT; i++)
        if (hit(&SPHERES[i], start, to_light) < distance) { lit = 0; break; }
      if (lit) {
        shade = 0.1 + 0.9 * facing;
        shine = dot(normal, unit(sub(to_light, along)));
        for (int i = 0; i < 6; i++) shine = shine * shine;
        shine = 0.6 * shine;
      }
    }
    Vec surface = add(scale(base, shade), (Vec){shine, shine, shine});
    color = add(color, scale(surface, weight * (1.0 - mirror)));
    weight = weight * mirror;
    along = sub(along, scale(normal, 2.0 * dot(along, normal)));
    from = start;
  }
  return color;
}

// A channel as 0 to 255, with a gamma of 2.
static unsigned char level(double c) {
  return (unsigned char)floor(255.0 * sqrt(c < 1.0 ? c : 1.0) + 0.5);
}

static void render(int width, int height, unsigned char *out) {
  double aspect = (double)width / height;
  for (int y = 0; y < height; y++)
    for (int x = 0; x < width; x++) {
      double across = (2.0 * (x + 0.5) / width - 1.0) * aspect;
      double up = 1.0 - 2.0 * (y + 0.5) / height;
      Vec c = trace(EYE, unit((Vec){across, up - 0.1, 1.8}));
      *out++ = level(c.x);
      *out++ = level(c.y);
      *out++ = level(c.z);
    }
}

int main(int argc, char **argv) {
  int width = atoi(argv[1]), height = atoi(argv[2]), runs = atoi(argv[3]);
  unsigned char *pixels = malloc(width * height * 3);
  for (int i = 0; i < runs; i++) {
    struct timespec a, b;
    clock_gettime(CLOCK_MONOTONIC, &a);
    render(width, height, pixels);
    clock_gettime(CLOCK_MONOTONIC, &b);
    printf("%.3f\n", (b.tv_sec - a.tv_sec) * 1e3 + (b.tv_nsec - a.tv_nsec) / 1e6);
  }
  FILE *f = fopen(argv[4], "wb");
  fprintf(f, "P6\n%d %d\n255\n", width, height);
  fwrite(pixels, 1, width * height * 3, f);
  fclose(f);
}

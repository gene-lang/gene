// The ray tracer of ../README.md in JavaScript, for Node and Bun.
//   node raytracer.mjs WIDTH HEIGHT RUNS OUT.ppm
import { writeFileSync } from "node:fs";

class Vec {
  constructor(x, y, z) { this.x = x; this.y = y; this.z = z; }
  add(b) { return new Vec(this.x + b.x, this.y + b.y, this.z + b.z); }
  sub(b) { return new Vec(this.x - b.x, this.y - b.y, this.z - b.z); }
  scale(k) { return new Vec(this.x * k, this.y * k, this.z * k); }
  dot(b) { return this.x * b.x + this.y * b.y + this.z * b.z; }
  unit() { return this.scale(1.0 / Math.sqrt(this.dot(this))); }
}

const NEAR = 0.0001, FAR = 1e30, BOUNCES = 5;
const EYE = new Vec(0.0, 1.4, -5.0), LIGHT = new Vec(-4.0, 6.0, -4.0);

class Sphere {
  constructor(center, radius, color, mirror) {
    this.center = center; this.radius = radius; this.color = color; this.mirror = mirror;
  }
  // The distance along the ray to the sphere, or FAR.
  hit(from, along) {
    const offset = from.sub(this.center);
    const b = offset.dot(along);
    const inside = b * b - (offset.dot(offset) - this.radius * this.radius);
    if (inside <= 0.0) return FAR;
    const root = Math.sqrt(inside);
    if (-b - root > NEAR) return -b - root;
    if (-b + root > NEAR) return -b + root;
    return FAR;
  }
}

const SPHERES = [
  new Sphere(new Vec(0.0, 1.0, 0.0), 1.0, new Vec(0.9, 0.9, 0.9), 0.8),
  new Sphere(new Vec(-2.1, 0.7, 0.4), 0.7, new Vec(0.9, 0.2, 0.15), 0.2),
  new Sphere(new Vec(2.0, 0.8, 0.5), 0.8, new Vec(0.15, 0.35, 0.9), 0.3),
  new Sphere(new Vec(-0.8, 0.35, -1.6), 0.35, new Vec(0.95, 0.75, 0.1), 0.1),
  new Sphere(new Vec(0.9, 0.3, -1.7), 0.3, new Vec(0.2, 0.8, 0.3), 0.1),
  new Sphere(new Vec(0.4, 2.6, 2.5), 0.9, new Vec(0.7, 0.3, 0.8), 0.4),
];

function trace(from, along) {
  let color = new Vec(0.0, 0.0, 0.0);
  let weight = 1.0;
  for (let bounce = 0; bounce < BOUNCES; bounce++) {
    let nearest = FAR;
    let found = null;
    for (const s of SPHERES) {
      const t = s.hit(from, along);
      if (t < nearest) { nearest = t; found = s; }
    }
    if (along.y < 0.0) {
      const t = -from.y / along.y;
      if (t > NEAR && t < nearest) { nearest = t; found = null; }
    }
    if (nearest === FAR) {
      const k = 0.5 * (along.y + 1.0);
      const sky = new Vec(1.0, 1.0, 1.0).scale(1.0 - k).add(new Vec(0.35, 0.55, 0.95).scale(k));
      return color.add(sky.scale(weight));
    }
    const point = from.add(along.scale(nearest));
    let normal = new Vec(0.0, 1.0, 0.0);
    let base = new Vec(0.85, 0.85, 0.85);
    let mirror = 0.15;
    if (found) {
      normal = point.sub(found.center).scale(1.0 / found.radius);
      base = found.color;
      mirror = found.mirror;
    } else {
      const cell = Math.floor(point.x) + Math.floor(point.z);
      if (cell - 2.0 * Math.floor(cell / 2.0) !== 0.0) base = new Vec(0.2, 0.2, 0.2);
    }
    const start = point.add(normal.scale(NEAR));
    let toLight = LIGHT.sub(start);
    const distance = Math.sqrt(toLight.dot(toLight));
    toLight = toLight.scale(1.0 / distance);
    const facing = normal.dot(toLight);
    let shade = 0.1, shine = 0.0;
    if (facing > 0.0) {
      let lit = true;
      for (const s of SPHERES)
        if (s.hit(start, toLight) < distance) { lit = false; break; }
      if (lit) {
        shade = 0.1 + 0.9 * facing;
        shine = normal.dot(toLight.sub(along).unit());
        for (let i = 0; i < 6; i++) shine = shine * shine;
        shine = 0.6 * shine;
      }
    }
    const surface = base.scale(shade).add(new Vec(shine, shine, shine));
    color = color.add(surface.scale(weight * (1.0 - mirror)));
    weight = weight * mirror;
    along = along.sub(normal.scale(2.0 * along.dot(normal)));
    from = start;
  }
  return color;
}

// A channel as 0 to 255, with a gamma of 2.
const level = (c) => Math.floor(255.0 * Math.sqrt(c < 1.0 ? c : 1.0) + 0.5);

function render(width, height, out) {
  const aspect = width / height;
  let at = 0;
  for (let y = 0; y < height; y++)
    for (let x = 0; x < width; x++) {
      const across = (2.0 * (x + 0.5) / width - 1.0) * aspect;
      const up = 1.0 - 2.0 * (y + 0.5) / height;
      const c = trace(EYE, new Vec(across, up - 0.1, 1.8).unit());
      out[at++] = level(c.x);
      out[at++] = level(c.y);
      out[at++] = level(c.z);
    }
}

const [width, height, runs] = process.argv.slice(2, 5).map(Number);
const pixels = new Uint8Array(width * height * 3);
for (let i = 0; i < runs; i++) {
  const start = performance.now();
  render(width, height, pixels);
  console.log((performance.now() - start).toFixed(3));
}
writeFileSync(process.argv[5], Buffer.concat([Buffer.from(`P6\n${width} ${height}\n255\n`), pixels]));

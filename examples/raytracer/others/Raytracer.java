// The ray tracer of ../README.md in Java.
//   java Raytracer.java WIDTH HEIGHT RUNS OUT.ppm
import java.io.*;

public class Raytracer {
  record Vec(double x, double y, double z) {
    Vec add(Vec b) { return new Vec(x + b.x, y + b.y, z + b.z); }
    Vec sub(Vec b) { return new Vec(x - b.x, y - b.y, z - b.z); }
    Vec scale(double k) { return new Vec(x * k, y * k, z * k); }
    double dot(Vec b) { return x * b.x + y * b.y + z * b.z; }
    Vec unit() { return scale(1.0 / Math.sqrt(dot(this))); }
  }

  static final double NEAR = 0.0001, FAR = 1e30;
  static final int BOUNCES = 5;
  static final Vec EYE = new Vec(0.0, 1.4, -5.0), LIGHT = new Vec(-4.0, 6.0, -4.0);

  record Sphere(Vec center, double radius, Vec color, double mirror) {
    // The distance along the ray to the sphere, or FAR.
    double hit(Vec from, Vec along) {
      Vec offset = from.sub(center);
      double b = offset.dot(along);
      double inside = b * b - (offset.dot(offset) - radius * radius);
      if (inside <= 0.0) return FAR;
      double root = Math.sqrt(inside);
      if (-b - root > NEAR) return -b - root;
      if (-b + root > NEAR) return -b + root;
      return FAR;
    }
  }

  static final Sphere[] SPHERES = {
    new Sphere(new Vec(0.0, 1.0, 0.0), 1.0, new Vec(0.9, 0.9, 0.9), 0.8),
    new Sphere(new Vec(-2.1, 0.7, 0.4), 0.7, new Vec(0.9, 0.2, 0.15), 0.2),
    new Sphere(new Vec(2.0, 0.8, 0.5), 0.8, new Vec(0.15, 0.35, 0.9), 0.3),
    new Sphere(new Vec(-0.8, 0.35, -1.6), 0.35, new Vec(0.95, 0.75, 0.1), 0.1),
    new Sphere(new Vec(0.9, 0.3, -1.7), 0.3, new Vec(0.2, 0.8, 0.3), 0.1),
    new Sphere(new Vec(0.4, 2.6, 2.5), 0.9, new Vec(0.7, 0.3, 0.8), 0.4),
  };

  static Vec trace(Vec from, Vec along) {
    Vec color = new Vec(0.0, 0.0, 0.0);
    double weight = 1.0;
    for (int bounce = 0; bounce < BOUNCES; bounce++) {
      double nearest = FAR;
      Sphere found = null;
      for (Sphere s : SPHERES) {
        double t = s.hit(from, along);
        if (t < nearest) { nearest = t; found = s; }
      }
      if (along.y < 0.0) {
        double t = -from.y / along.y;
        if (t > NEAR && t < nearest) { nearest = t; found = null; }
      }
      if (nearest == FAR) {
        double k = 0.5 * (along.y + 1.0);
        Vec sky = new Vec(1.0, 1.0, 1.0).scale(1.0 - k).add(new Vec(0.35, 0.55, 0.95).scale(k));
        return color.add(sky.scale(weight));
      }
      Vec point = from.add(along.scale(nearest));
      Vec normal = new Vec(0.0, 1.0, 0.0);
      Vec base = new Vec(0.85, 0.85, 0.85);
      double mirror = 0.15;
      if (found != null) {
        normal = point.sub(found.center).scale(1.0 / found.radius);
        base = found.color;
        mirror = found.mirror;
      } else {
        double cell = Math.floor(point.x) + Math.floor(point.z);
        if (cell - 2.0 * Math.floor(cell / 2.0) != 0.0) base = new Vec(0.2, 0.2, 0.2);
      }
      Vec start = point.add(normal.scale(NEAR));
      Vec toLight = LIGHT.sub(start);
      double distance = Math.sqrt(toLight.dot(toLight));
      toLight = toLight.scale(1.0 / distance);
      double facing = normal.dot(toLight);
      double shade = 0.1, shine = 0.0;
      if (facing > 0.0) {
        boolean lit = true;
        for (Sphere s : SPHERES)
          if (s.hit(start, toLight) < distance) { lit = false; break; }
        if (lit) {
          shade = 0.1 + 0.9 * facing;
          shine = normal.dot(toLight.sub(along).unit());
          for (int i = 0; i < 6; i++) shine = shine * shine;
          shine = 0.6 * shine;
        }
      }
      Vec surface = base.scale(shade).add(new Vec(shine, shine, shine));
      color = color.add(surface.scale(weight * (1.0 - mirror)));
      weight = weight * mirror;
      along = along.sub(normal.scale(2.0 * along.dot(normal)));
      from = start;
    }
    return color;
  }

  // A channel as 0 to 255, with a gamma of 2.
  static byte level(double c) {
    return (byte) (int) Math.floor(255.0 * Math.sqrt(c < 1.0 ? c : 1.0) + 0.5);
  }

  static void render(int width, int height, byte[] out) {
    double aspect = (double) width / height;
    int at = 0;
    for (int y = 0; y < height; y++)
      for (int x = 0; x < width; x++) {
        double across = (2.0 * (x + 0.5) / width - 1.0) * aspect;
        double up = 1.0 - 2.0 * (y + 0.5) / height;
        Vec c = trace(EYE, new Vec(across, up - 0.1, 1.8).unit());
        out[at++] = level(c.x);
        out[at++] = level(c.y);
        out[at++] = level(c.z);
      }
  }

  public static void main(String[] args) throws IOException {
    int width = Integer.parseInt(args[0]), height = Integer.parseInt(args[1]);
    byte[] pixels = new byte[width * height * 3];
    for (int i = 0; i < Integer.parseInt(args[2]); i++) {
      long start = System.nanoTime();
      render(width, height, pixels);
      System.out.printf("%.3f%n", (System.nanoTime() - start) / 1e6);
    }
    try (OutputStream f = new FileOutputStream(args[3])) {
      f.write(("P6\n" + width + " " + height + "\n255\n").getBytes());
      f.write(pixels);
    }
  }
}

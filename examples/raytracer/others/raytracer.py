# The ray tracer of ../README.md in Python.
#   python3 raytracer.py WIDTH HEIGHT RUNS OUT.ppm
import sys
import time
from math import floor, sqrt


class Vec:
    __slots__ = ("x", "y", "z")

    def __init__(self, x, y, z):
        self.x = x
        self.y = y
        self.z = z

    def add(self, b):
        return Vec(self.x + b.x, self.y + b.y, self.z + b.z)

    def sub(self, b):
        return Vec(self.x - b.x, self.y - b.y, self.z - b.z)

    def scale(self, k):
        return Vec(self.x * k, self.y * k, self.z * k)

    def dot(self, b):
        return self.x * b.x + self.y * b.y + self.z * b.z

    def unit(self):
        return self.scale(1.0 / sqrt(self.dot(self)))


NEAR = 0.0001
FAR = 1e30
BOUNCES = 5
EYE = Vec(0.0, 1.4, -5.0)
LIGHT = Vec(-4.0, 6.0, -4.0)


class Sphere:
    __slots__ = ("center", "radius", "color", "mirror")

    def __init__(self, center, radius, color, mirror):
        self.center = center
        self.radius = radius
        self.color = color
        self.mirror = mirror

    def hit(self, start, along):
        """The distance along the ray to the sphere, or FAR."""
        offset = start.sub(self.center)
        b = offset.dot(along)
        inside = b * b - (offset.dot(offset) - self.radius * self.radius)
        if inside <= 0.0:
            return FAR
        root = sqrt(inside)
        if -b - root > NEAR:
            return -b - root
        if -b + root > NEAR:
            return -b + root
        return FAR


SPHERES = [
    Sphere(Vec(0.0, 1.0, 0.0), 1.0, Vec(0.9, 0.9, 0.9), 0.8),
    Sphere(Vec(-2.1, 0.7, 0.4), 0.7, Vec(0.9, 0.2, 0.15), 0.2),
    Sphere(Vec(2.0, 0.8, 0.5), 0.8, Vec(0.15, 0.35, 0.9), 0.3),
    Sphere(Vec(-0.8, 0.35, -1.6), 0.35, Vec(0.95, 0.75, 0.1), 0.1),
    Sphere(Vec(0.9, 0.3, -1.7), 0.3, Vec(0.2, 0.8, 0.3), 0.1),
    Sphere(Vec(0.4, 2.6, 2.5), 0.9, Vec(0.7, 0.3, 0.8), 0.4),
]


def trace(origin, along):
    color = Vec(0.0, 0.0, 0.0)
    weight = 1.0
    for _ in range(BOUNCES):
        nearest = FAR
        found = None
        for s in SPHERES:
            t = s.hit(origin, along)
            if t < nearest:
                nearest = t
                found = s
        if along.y < 0.0:
            t = -origin.y / along.y
            if NEAR < t < nearest:
                nearest = t
                found = None
        if nearest == FAR:
            k = 0.5 * (along.y + 1.0)
            sky = Vec(1.0, 1.0, 1.0).scale(1.0 - k).add(Vec(0.35, 0.55, 0.95).scale(k))
            return color.add(sky.scale(weight))
        point = origin.add(along.scale(nearest))
        normal = Vec(0.0, 1.0, 0.0)
        base = Vec(0.85, 0.85, 0.85)
        mirror = 0.15
        if found:
            normal = point.sub(found.center).scale(1.0 / found.radius)
            base = found.color
            mirror = found.mirror
        else:
            cell = floor(point.x) + floor(point.z)
            if cell - 2.0 * floor(cell / 2.0) != 0.0:
                base = Vec(0.2, 0.2, 0.2)
        start = point.add(normal.scale(NEAR))
        to_light = LIGHT.sub(start)
        distance = sqrt(to_light.dot(to_light))
        to_light = to_light.scale(1.0 / distance)
        facing = normal.dot(to_light)
        shade = 0.1
        shine = 0.0
        if facing > 0.0:
            lit = True
            for s in SPHERES:
                if s.hit(start, to_light) < distance:
                    lit = False
                    break
            if lit:
                shade = 0.1 + 0.9 * facing
                shine = normal.dot(to_light.sub(along).unit())
                for _ in range(6):
                    shine = shine * shine
                shine = 0.6 * shine
        surface = base.scale(shade).add(Vec(shine, shine, shine))
        color = color.add(surface.scale(weight * (1.0 - mirror)))
        weight = weight * mirror
        along = along.sub(normal.scale(2.0 * along.dot(normal)))
        origin = start
    return color


def level(c):
    """A channel as 0 to 255, with a gamma of 2."""
    return floor(255.0 * sqrt(c if c < 1.0 else 1.0) + 0.5)


def render(width, height):
    out = bytearray()
    aspect = width / height
    for y in range(height):
        for x in range(width):
            across = (2.0 * (x + 0.5) / width - 1.0) * aspect
            up = 1.0 - 2.0 * (y + 0.5) / height
            c = trace(EYE, Vec(across, up - 0.1, 1.8).unit())
            out.append(level(c.x))
            out.append(level(c.y))
            out.append(level(c.z))
    return out


width, height, runs = map(int, sys.argv[1:4])
for _ in range(runs):
    began = time.perf_counter()
    pixels = render(width, height)
    print("%.3f" % ((time.perf_counter() - began) * 1000), flush=True)
with open(sys.argv[4], "wb") as f:
    f.write(b"P6\n%d %d\n255\n" % (width, height) + pixels)

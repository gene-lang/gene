# The ray tracer of ../README.md in Ruby.
#   ruby raytracer.rb WIDTH HEIGHT RUNS OUT.ppm
class Vec
  attr_reader :x, :y, :z

  def initialize(x, y, z)
    @x = x
    @y = y
    @z = z
  end

  def add(b)
    Vec.new(@x + b.x, @y + b.y, @z + b.z)
  end

  def sub(b)
    Vec.new(@x - b.x, @y - b.y, @z - b.z)
  end

  def scale(k)
    Vec.new(@x * k, @y * k, @z * k)
  end

  def dot(b)
    @x * b.x + @y * b.y + @z * b.z
  end

  def unit
    scale(1.0 / Math.sqrt(dot(self)))
  end
end

NEAR = 0.0001
FAR = 1e30
BOUNCES = 5
EYE = Vec.new(0.0, 1.4, -5.0)
LIGHT = Vec.new(-4.0, 6.0, -4.0)

class Sphere
  attr_reader :center, :radius, :color, :mirror

  def initialize(center, radius, color, mirror)
    @center = center
    @radius = radius
    @color = color
    @mirror = mirror
  end

  # The distance along the ray to the sphere, or FAR.
  def hit(from, along)
    offset = from.sub(@center)
    b = offset.dot(along)
    inside = b * b - (offset.dot(offset) - @radius * @radius)
    return FAR if inside <= 0.0
    root = Math.sqrt(inside)
    return -b - root if -b - root > NEAR
    return -b + root if -b + root > NEAR
    FAR
  end
end

SPHERES = [
  Sphere.new(Vec.new(0.0, 1.0, 0.0), 1.0, Vec.new(0.9, 0.9, 0.9), 0.8),
  Sphere.new(Vec.new(-2.1, 0.7, 0.4), 0.7, Vec.new(0.9, 0.2, 0.15), 0.2),
  Sphere.new(Vec.new(2.0, 0.8, 0.5), 0.8, Vec.new(0.15, 0.35, 0.9), 0.3),
  Sphere.new(Vec.new(-0.8, 0.35, -1.6), 0.35, Vec.new(0.95, 0.75, 0.1), 0.1),
  Sphere.new(Vec.new(0.9, 0.3, -1.7), 0.3, Vec.new(0.2, 0.8, 0.3), 0.1),
  Sphere.new(Vec.new(0.4, 2.6, 2.5), 0.9, Vec.new(0.7, 0.3, 0.8), 0.4)
].freeze

def trace(from, along)
  color = Vec.new(0.0, 0.0, 0.0)
  weight = 1.0
  BOUNCES.times do
    nearest = FAR
    found = nil
    SPHERES.each do |s|
      t = s.hit(from, along)
      if t < nearest
        nearest = t
        found = s
      end
    end
    if along.y < 0.0
      t = -from.y / along.y
      if t > NEAR && t < nearest
        nearest = t
        found = nil
      end
    end
    if nearest == FAR
      k = 0.5 * (along.y + 1.0)
      sky = Vec.new(1.0, 1.0, 1.0).scale(1.0 - k).add(Vec.new(0.35, 0.55, 0.95).scale(k))
      return color.add(sky.scale(weight))
    end
    point = from.add(along.scale(nearest))
    normal = Vec.new(0.0, 1.0, 0.0)
    base = Vec.new(0.85, 0.85, 0.85)
    mirror = 0.15
    if found
      normal = point.sub(found.center).scale(1.0 / found.radius)
      base = found.color
      mirror = found.mirror
    else
      cell = point.x.floor + point.z.floor
      base = Vec.new(0.2, 0.2, 0.2) if cell - 2.0 * (cell / 2.0).floor != 0.0
    end
    start = point.add(normal.scale(NEAR))
    to_light = LIGHT.sub(start)
    distance = Math.sqrt(to_light.dot(to_light))
    to_light = to_light.scale(1.0 / distance)
    facing = normal.dot(to_light)
    shade = 0.1
    shine = 0.0
    if facing > 0.0 && SPHERES.none? { |s| s.hit(start, to_light) < distance }
      shade = 0.1 + 0.9 * facing
      shine = normal.dot(to_light.sub(along).unit)
      6.times { shine = shine * shine }
      shine = 0.6 * shine
    end
    surface = base.scale(shade).add(Vec.new(shine, shine, shine))
    color = color.add(surface.scale(weight * (1.0 - mirror)))
    weight = weight * mirror
    along = along.sub(normal.scale(2.0 * along.dot(normal)))
    from = start
  end
  color
end

# A channel as 0 to 255, with a gamma of 2.
def level(c)
  (255.0 * Math.sqrt(c < 1.0 ? c : 1.0) + 0.5).floor
end

def render(width, height)
  out = []
  aspect = width.to_f / height
  height.times do |y|
    width.times do |x|
      across = (2.0 * (x + 0.5) / width - 1.0) * aspect
      up = 1.0 - 2.0 * (y + 0.5) / height
      c = trace(EYE, Vec.new(across, up - 0.1, 1.8).unit)
      out << level(c.x) << level(c.y) << level(c.z)
    end
  end
  out.pack("C*")
end

width, height, runs = ARGV[0, 3].map(&:to_i)
pixels = nil
runs.times do
  began = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  pixels = render(width, height)
  puts format("%.3f", (Process.clock_gettime(Process::CLOCK_MONOTONIC) - began) * 1000)
  $stdout.flush
end
File.binwrite(ARGV[3], "P6\n#{width} #{height}\n255\n" + pixels)

-- The ray tracer of ../README.md in Lua.
--   lua raytracer.lua WIDTH HEIGHT RUNS OUT.ppm
local sqrt, floor = math.sqrt, math.floor

local Vec = {}
Vec.__index = Vec
local function vec(x, y, z) return setmetatable({x = x, y = y, z = z}, Vec) end
function Vec:add(b) return vec(self.x + b.x, self.y + b.y, self.z + b.z) end
function Vec:sub(b) return vec(self.x - b.x, self.y - b.y, self.z - b.z) end
function Vec:scale(k) return vec(self.x * k, self.y * k, self.z * k) end
function Vec:dot(b) return self.x * b.x + self.y * b.y + self.z * b.z end
function Vec:unit() return self:scale(1.0 / sqrt(self:dot(self))) end

local NEAR, FAR, BOUNCES = 0.0001, 1e30, 5
local EYE, LIGHT = vec(0.0, 1.4, -5.0), vec(-4.0, 6.0, -4.0)

local Sphere = {}
Sphere.__index = Sphere
local function sphere(center, radius, color, mirror)
  return setmetatable({center = center, radius = radius, color = color, mirror = mirror}, Sphere)
end
-- The distance along the ray to the sphere, or FAR.
function Sphere:hit(from, along)
  local offset = from:sub(self.center)
  local b = offset:dot(along)
  local inside = b * b - (offset:dot(offset) - self.radius * self.radius)
  if inside <= 0.0 then return FAR end
  local root = sqrt(inside)
  if -b - root > NEAR then return -b - root end
  if -b + root > NEAR then return -b + root end
  return FAR
end

local SPHERES = {
  sphere(vec(0.0, 1.0, 0.0), 1.0, vec(0.9, 0.9, 0.9), 0.8),
  sphere(vec(-2.1, 0.7, 0.4), 0.7, vec(0.9, 0.2, 0.15), 0.2),
  sphere(vec(2.0, 0.8, 0.5), 0.8, vec(0.15, 0.35, 0.9), 0.3),
  sphere(vec(-0.8, 0.35, -1.6), 0.35, vec(0.95, 0.75, 0.1), 0.1),
  sphere(vec(0.9, 0.3, -1.7), 0.3, vec(0.2, 0.8, 0.3), 0.1),
  sphere(vec(0.4, 2.6, 2.5), 0.9, vec(0.7, 0.3, 0.8), 0.4),
}

local function trace(from, along)
  local color = vec(0.0, 0.0, 0.0)
  local weight = 1.0
  for _ = 1, BOUNCES do
    local nearest, found = FAR, nil
    for _, s in ipairs(SPHERES) do
      local t = s:hit(from, along)
      if t < nearest then nearest, found = t, s end
    end
    if along.y < 0.0 then
      local t = -from.y / along.y
      if t > NEAR and t < nearest then nearest, found = t, nil end
    end
    if nearest == FAR then
      local k = 0.5 * (along.y + 1.0)
      local sky = vec(1.0, 1.0, 1.0):scale(1.0 - k):add(vec(0.35, 0.55, 0.95):scale(k))
      return color:add(sky:scale(weight))
    end
    local point = from:add(along:scale(nearest))
    local normal, base, mirror = vec(0.0, 1.0, 0.0), vec(0.85, 0.85, 0.85), 0.15
    if found then
      normal = point:sub(found.center):scale(1.0 / found.radius)
      base = found.color
      mirror = found.mirror
    else
      local cell = floor(point.x) + floor(point.z)
      if cell - 2.0 * floor(cell / 2.0) ~= 0.0 then base = vec(0.2, 0.2, 0.2) end
    end
    local start = point:add(normal:scale(NEAR))
    local to_light = LIGHT:sub(start)
    local distance = sqrt(to_light:dot(to_light))
    to_light = to_light:scale(1.0 / distance)
    local facing = normal:dot(to_light)
    local shade, shine = 0.1, 0.0
    if facing > 0.0 then
      local lit = true
      for _, s in ipairs(SPHERES) do
        if s:hit(start, to_light) < distance then
          lit = false
          break
        end
      end
      if lit then
        shade = 0.1 + 0.9 * facing
        shine = normal:dot(to_light:sub(along):unit())
        for _ = 1, 6 do shine = shine * shine end
        shine = 0.6 * shine
      end
    end
    local surface = base:scale(shade):add(vec(shine, shine, shine))
    color = color:add(surface:scale(weight * (1.0 - mirror)))
    weight = weight * mirror
    along = along:sub(normal:scale(2.0 * along:dot(normal)))
    from = start
  end
  return color
end

-- A channel as 0 to 255, with a gamma of 2.
local function level(c) return floor(255.0 * sqrt(c < 1.0 and c or 1.0) + 0.5) end

local function render(width, height)
  local out = {}
  local aspect = width / height
  for y = 0, height - 1 do
    for x = 0, width - 1 do
      local across = (2.0 * (x + 0.5) / width - 1.0) * aspect
      local up = 1.0 - 2.0 * (y + 0.5) / height
      local c = trace(EYE, vec(across, up - 0.1, 1.8):unit())
      out[#out + 1] = string.char(level(c.x), level(c.y), level(c.z))
    end
  end
  return table.concat(out)
end

local width, height, runs = tonumber(arg[1]), tonumber(arg[2]), tonumber(arg[3])
local pixels
for _ = 1, runs do
  local began = os.clock()
  pixels = render(width, height)
  print(string.format("%.3f", (os.clock() - began) * 1000))
end
local f = assert(io.open(arg[4], "wb"))
f:write(string.format("P6\n%d %d\n255\n", width, height), pixels)
f:close()

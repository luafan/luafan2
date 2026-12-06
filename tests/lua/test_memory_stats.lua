-- Tests for the optional, byte-valued process memory diagnostics API.
local T = require("test_framework")
local fan = require("fan")

local s = T.suite("fan.memory_stats")

local byte_fields = {
  "rss_bytes", "physical_footprint_bytes", "anonymous_rss_bytes",
  "file_rss_bytes", "shared_rss_bytes", "swap_bytes", "peak_rss_bytes",
  "malloc_in_use_bytes", "malloc_reserved_bytes", "lua_gc_bytes",
  "sqlite_allocated_bytes",
}

local function nonnegative_number(value, name)
  T.is_type(value, "number", name .. " must be a number when present")
  T.truthy(value == value and value >= 0 and value < math.huge,
           name .. " must be finite and nonnegative")
end

s:test("reports platform and allocator source", function()
  local stats = fan.memory_stats()
  T.is_type(stats, "table")
  T.is_type(stats.platform, "string")
  T.truthy(stats.platform == "macos" or stats.platform == "linux" or stats.platform == "unknown")
  T.is_type(stats.allocator_source, "string")
end)

s:test("present measurements are nonnegative byte counts", function()
  local stats = fan.memory_stats()
  nonnegative_number(stats.lua_gc_bytes, "lua_gc_bytes")
  for _, name in ipairs(byte_fields) do
    if stats[name] ~= nil then nonnegative_number(stats[name], name) end
  end
end)

s:test("platform measurements follow supported platform contract", function()
  local stats = fan.memory_stats()
  if stats.platform == "linux" then
    -- Linux reports RSS components and VmHWM from /proc/self/status when
    -- available. Physical footprint is an Apple-specific measurement.
    T.is_nil(stats.physical_footprint_bytes)
    for _, name in ipairs({"rss_bytes", "anonymous_rss_bytes", "file_rss_bytes",
                           "shared_rss_bytes", "swap_bytes", "peak_rss_bytes"}) do
      if stats[name] ~= nil then nonnegative_number(stats[name], name) end
    end
    -- VmHWM is the process high-water RSS, so it cannot be below current RSS.
    if stats.peak_rss_bytes ~= nil and stats.rss_bytes ~= nil then
      T.truthy(stats.peak_rss_bytes >= stats.rss_bytes,
               "peak_rss_bytes (VmHWM) must be >= rss_bytes (VmRSS)")
    end
    if stats.allocator_source == "glibc.mallinfo2" then
      nonnegative_number(stats.malloc_in_use_bytes, "malloc_in_use_bytes")
      nonnegative_number(stats.malloc_reserved_bytes, "malloc_reserved_bytes")
    else
      T.eq(stats.allocator_source, "unavailable")
      T.is_nil(stats.malloc_in_use_bytes)
      T.is_nil(stats.malloc_reserved_bytes)
    end
  elseif stats.platform == "macos" then
    if stats.allocator_source == "malloc_zone_statistics" then
      nonnegative_number(stats.malloc_in_use_bytes, "malloc_in_use_bytes")
      nonnegative_number(stats.malloc_reserved_bytes, "malloc_reserved_bytes")
    else
      T.eq(stats.allocator_source, "unavailable")
      T.is_nil(stats.malloc_in_use_bytes)
      T.is_nil(stats.malloc_reserved_bytes)
    end
  end
end)

os.exit(T.run(s))

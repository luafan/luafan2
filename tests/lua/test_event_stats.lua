-- Current event-base counters; no allocator hooks or historical tracking.
local T = require("test_framework")
local fan = require("fan")
local s = T.suite("fan.event_stats")

s:test("reports main-base state without creating a base", function()
  local before = fan.event_stats()
  local after = fan.event_stats()
  T.eq(before.scope, "main_event_base")
  T.is_type(before.base_initialized, "boolean")
  T.is_type(before.loop_running, "boolean")
  T.eq(before.base_initialized, false)
  T.eq(before.loop_running, false)
  T.eq(after.base_initialized, before.base_initialized)
  if not before.base_initialized then
    T.is_nil(before.added)
    T.is_nil(before.active)
    T.is_nil(before.virtual)
  end
end)

s:test("available counts are nonnegative integers", function()
  local stats = fan.event_stats()
  for _, key in ipairs({"added", "active", "virtual"}) do
    if stats[key] ~= nil then
      T.is_type(stats[key], "number")
      T.truthy(stats[key] >= 0 and stats[key] <= 2147483647 and stats[key] % 1 == 0)
    end
  end
end)

s:test("running loop exposes initialized base and counts", function()
  local stats
  fan.loop(function()
    fan.sleep(0.001)
    stats = fan.event_stats()
    -- Stop before assertions so a failed assertion cannot strand the loop.
    fan.loopbreak()
  end)
  T.eq(stats.base_initialized, true)
  T.eq(stats.loop_running, true)
  for _, key in ipairs({"added", "active", "virtual"}) do
    T.is_type(stats[key], "number")
    T.truthy(stats[key] >= 0 and stats[key] % 1 == 0)
  end
  T.eq(fan.event_stats().loop_running, false)
end)

os.exit(T.run(s))

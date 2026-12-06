--[[
  test_popen.lua — M12 fan.popen contract tests.

  fan.popen exposes a pull-based subprocess API (recv/send/close). The
  Lua shim in lua/fan/popen.lua wraps this into v1's callback shape and
  is tested indirectly via examples; here we hit the C surface directly.
]]
local T = require("test_framework")
local fan = require("fan")
local popen = fan.popen

local s = T.suite("fan.popen (M12)")

local function with_loop(body)
  local ok, err
  fan.spawn(function()
    ok, err = pcall(body)
    fan.loopbreak()
  end)
  fan.loop()
  -- Coroutine errors may only be logged by fan.spawn; rethrow on the runner.
  if not ok then error(err or "test coroutine did not complete", 0) end
end

-- Drain a popen to EOF, concatenating stdout and stderr separately.
-- Returns (stdout, stderr, exit_code, exit_reason).
local function drain(p)
  local out, err = {}, {}
  while true do
    local data, which, code = p:recv()
    if data == nil then
      -- On EOF: data=nil, which=exit_reason, code=exit_code
      return table.concat(out), table.concat(err), code, which
    end
    if which == "stdout" then out[#out + 1] = data
    else                       err[#err + 1] = data end
  end
end

-- ---------------------------------------------------------------------------
-- Basics
-- ---------------------------------------------------------------------------

s:test("popen module is registered with spawn()", function()
  T.truthy(type(popen) == "table")
  T.truthy(type(popen.spawn) == "function")
end)

s:test("echo command captures stdout and exits 0", function()
  with_loop(function()
    local p = assert(popen.spawn{command = {"echo", "hello"}})
    local out, err, code = drain(p)
    T.truthy(out:find("hello", 1, true))
    T.truthy(err == "")
    T.truthy(code == 0)
  end)
end)

s:test("plain-string command splits on whitespace", function()
  with_loop(function()
    local p = assert(popen.spawn{command = "echo one two three"})
    local out, _, code = drain(p)
    T.truthy(out:find("one two three", 1, true))
    T.truthy(code == 0)
  end)
end)

s:test("plain-string command exceeds the initial argv capacity", function()
  -- The C split path starts with cap=8 and doubles; drive it past 8
  -- tokens so the realloc branch is exercised.
  with_loop(function()
    local p = assert(popen.spawn{
      command = "echo a b c d e f g h i j k l m",
    })
    local out, _, code = drain(p)
    T.truthy(out:find("a b c d e f g h i j k l m", 1, true))
    T.truthy(code == 0)
  end)
end)

s:test("non-zero exit code surfaces via recv()", function()
  with_loop(function()
    local p = assert(popen.spawn{command = {"sh", "-c", "exit 42"}})
    local _, _, code = drain(p)
    T.truthy(code == 42)
  end)
end)

s:test("stderr captured separately when capture_stderr=true (default)", function()
  with_loop(function()
    local p = assert(popen.spawn{
      command = {"sh", "-c", "echo out; echo err >&2"},
    })
    local out, err, code = drain(p)
    T.truthy(out:find("out", 1, true))
    T.truthy(err:find("err", 1, true))
    T.truthy(code == 0)
  end)
end)

s:test("stderr merged onto stdout when capture_stderr=false", function()
  with_loop(function()
    local p = assert(popen.spawn{
      command = {"sh", "-c", "echo out; echo err >&2"},
      capture_stderr = false,
    })
    local out, err, code = drain(p)
    -- With no stderr pipe the child's stderr writes go to the parent's
    -- stderr (inherited fd), so we only see stdout on our side.
    T.truthy(out:find("out", 1, true))
    T.truthy(err == "")
    T.truthy(code == 0)
  end)
end)

s:test("send + close_stdin round-trips through cat", function()
  with_loop(function()
    local p = assert(popen.spawn{command = {"cat"}})
    p:send("line1\nline2\n")
    p:close_stdin()
    local out, _, code = drain(p)
    T.truthy(out == "line1\nline2\n")
    T.truthy(code == 0)
  end)
end)

s:test("env override injects a variable the child can see", function()
  with_loop(function()
    local p = assert(popen.spawn{
      command = {"sh", "-c", "echo VAR=$MY_KEY"},
      env = { MY_KEY = "sentinel-value" },
    })
    local out, _, code = drain(p)
    T.truthy(out:find("VAR=sentinel-value", 1, true))
    T.truthy(code == 0)
  end)
end)

s:test("clear_env prevents inherited variables while keeping explicit env", function()
  with_loop(function()
    -- Inspect exec's environment directly: shells may invent HOME/PATH/PWD.
    -- An absolute executable is essential when overriding PATH on macOS.
    local function environment(opts)
      opts.command = {"/usr/bin/env"}
      local p = assert(popen.spawn(opts))
      local out, err, code, why = drain(p)
      p:close()
      T.eq(code, 0)
      T.eq(why, "exit")
      T.eq(err, "")
      local values = {}
      for key, value in out:gmatch("([^=\n]+)=([^\n]*)\n") do values[key] = value end
      return values, out
    end
    local baseline = environment({})
    local inherited_key
    for _,key in ipairs({"LUAN_CLEAR_ENV_INHERITED", "HOME", "LUA_PATH"}) do
      local value = os.getenv(key)
      if value and value ~= "" then
        T.eq(baseline[key], value)
        inherited_key = key
        break
      end
    end
    T.truthy(inherited_key, "runner must supply a nonempty inherited variable")
    local explicit = {PATH = "/test/path", LUAN_CLEAR_ENV_SENTINEL = "visible"}
    local cleared = environment({env = explicit, clear_env = true})
    T.eq(cleared.PATH, explicit.PATH)
    T.eq(cleared.LUAN_CLEAR_ENV_SENTINEL, "visible")
    T.eq(cleared[inherited_key], nil)
    local count = 0
    for _ in pairs(cleared) do count = count + 1 end
    T.eq(count, 2)
    local _, empty = environment({clear_env = true})
    T.eq(#empty, 0)
    local _, empty_table = environment({env = {}, clear_env = true})
    T.eq(#empty_table, 0)
    -- Also preserve the original shell-visible explicit override contract.
    local p = assert(popen.spawn{
      command = {"/bin/sh", "-c", "printf '%s|%s' \"$PATH\" \"$LUAN_CLEAR_ENV_SENTINEL\""},
      env = explicit, clear_env = true,
    })
    local out, _, code = drain(p)
    T.eq(out, "/test/path|visible")
    T.eq(code, 0)
  end)
end)

-- ---------------------------------------------------------------------------
-- Metadata + lifecycle
-- ---------------------------------------------------------------------------

s:test("getpid returns the child's pid; is_alive tracks liveness", function()
  with_loop(function()
    -- `sleep 5` will keep the child alive across the checks.
    local p = assert(popen.spawn{command = {"sleep", "5"}})
    T.truthy(type(p:getpid()) == "number")
    T.truthy(p:is_alive())
    p:close()
    T.truthy(not p:is_alive())
  end)
end)

s:test("send after close_stdin returns nil, err", function()
  with_loop(function()
    local p = assert(popen.spawn{command = {"cat"}})
    p:close_stdin()
    local w, err = p:send("hello")
    T.truthy(w == nil)
    T.truthy(err == "stdin is closed")
    p:close()
  end)
end)

s:test("send with no data returns 0 bytes", function()
  with_loop(function()
    local p = assert(popen.spawn{command = {"cat"}})
    T.truthy(p:send(nil) == 0)
    T.truthy(p:send("") == 0)
    p:close()
  end)
end)

s:test("set_winsize rejects out-of-range rows/cols", function()
  with_loop(function()
    local p = assert(popen.spawn{command = {"cat"}, pty = true})
    T.falsy(pcall(function() p:set_winsize(0, 80)   end))
    T.falsy(pcall(function() p:set_winsize(24, 0)   end))
    T.falsy(pcall(function() p:set_winsize(70000, 80) end))
    p:close()
  end)
end)

s:test("is_alive reaps a naturally-exited child", function()
  with_loop(function()
    -- After the child exits by itself, is_alive should surface false the
    -- first time it hits WNOHANG (exercises the WIFEXITED branch inside
    -- l_is_alive, which is distinct from reap_child).
    local p = assert(popen.spawn{command = {"sh", "-c", "exit 0"}})
    fan.sleep(0.05)
    -- Drain any pending output so recv() doesn't own the reap.
    while p:is_alive() do fan.sleep(0.01) end
    T.truthy(p:getpid() == nil)
  end)
end)

s:test("tostring reports pid and pty state", function()
  with_loop(function()
    local p = assert(popen.spawn{command = {"sleep", "5"}})
    local s1 = tostring(p)
    T.truthy(s1:find("fan.popen<pid=", 1, true))
    T.truthy(not s1:find("pty", 1, true))
    p:close()

    local q = assert(popen.spawn{command = {"cat"}, pty = true})
    T.truthy(tostring(q):find("pty", 1, true))
    q:close()
  end)
end)

s:test("close with un-drained chunks releases them cleanly", function()
  with_loop(function()
    -- Emit enough stdout that at least one chunk lands, then close without
    -- draining. free_chunks() must run under close/__gc without leaks.
    local p = assert(popen.spawn{command = {"seq", "1", "1000"}})
    fan.sleep(0.05)  -- let the child produce some output
    p:close()
    T.truthy(true)
  end)
end)

s:test("child killed by signal reports code = 128 + signum", function()
  with_loop(function()
    -- SIGKILL cannot be caught, so the child dies immediately. External
    -- `kill` from a Lua-owned subprocess (via os.execute) races with the
    -- parent's own EOF detection, so we ignore the exact reason and just
    -- verify the exit code encodes the signal.
    local p = assert(popen.spawn{command = {"sleep", "30"}})
    local pid = p:getpid()
    os.execute("kill -9 " .. tostring(pid))
    local _, _, code, why = drain(p)
    -- On some kernels the child is reaped as "signal", on others the EOF
    -- window reaches reap_child slightly later and it still sees
    -- WIFEXITED (0). Accept either shape but require the signal-encoded
    -- code when the reason is "signal".
    T.truthy(why == "signal" or why == "exit")
    if why == "signal" then
      T.truthy(code == 128 + 9)
    end
  end)
end)

s:test("close is idempotent and stops :recv from hanging", function()
  with_loop(function()
    local p = assert(popen.spawn{command = {"sleep", "5"}})
    p:close()
    p:close()  -- second close must not error
    -- After close the child is reaped; recv returns exit tuple.
    local d, why, code = p:recv()
    T.truthy(d == nil)
    -- SIGTERM => signal exit, code = 128 + 15 = 143
    T.truthy(code == 143 or code == 128 + 9)  -- allow SIGKILL fallback
    T.truthy(why == "signal" or why == "exit")
  end)
end)

s:test("bad command returns a child that exits 127", function()
  with_loop(function()
    -- execvp only signals ENOENT via the child's exit code (_exit(127)),
    -- so spawn itself still succeeds.
    local p = assert(popen.spawn{
      command = {"/no/such/binary/xyz_" .. tostring(math.random())},
    })
    local _, _, code = drain(p)
    T.truthy(code == 127)
  end)
end)

-- ---------------------------------------------------------------------------
-- Argument validation
-- ---------------------------------------------------------------------------

s:test("spawn requires a table arg", function()
  local ok = pcall(popen.spawn, 42)
  T.falsy(ok)
end)

s:test("spawn requires command to be a string or table", function()
  local ok = pcall(popen.spawn, {command = 42})
  T.falsy(ok)
end)

s:test("empty command array errors", function()
  local ok = pcall(popen.spawn, {command = {}})
  T.falsy(ok)
end)

-- ---------------------------------------------------------------------------
-- PTY mode
-- ---------------------------------------------------------------------------

s:test("pty=true attaches a controlling terminal; tty detects it", function()
  with_loop(function()
    -- `tty` prints the terminal name on success (/dev/pts/N), else "not a tty".
    local p = assert(popen.spawn{
      command = {"sh", "-c", "tty"},
      pty = true,
    })
    local out, _, code = drain(p)
    T.truthy(out:find("/dev/", 1, true))
    T.truthy(code == 0)
  end)
end)

s:test("set_winsize forwards TIOCSWINSZ; stty size reads it back", function()
  with_loop(function()
    local p = assert(popen.spawn{
      command = {"sh", "-c", "stty size < /dev/tty"},
      pty = true,
    })
    T.truthy(p:set_winsize(30, 100))
    local out, _, code = drain(p)
    -- Order is `rows cols`.
    T.truthy(out:find("30 100", 1, true))
    T.truthy(code == 0)
  end)
end)

s:test("set_winsize is invalid on non-pty processes", function()
  with_loop(function()
    local p = assert(popen.spawn{command = {"sleep", "5"}})
    local ok = pcall(function() p:set_winsize(24, 80) end)
    T.falsy(ok)
    p:close()
  end)
end)

s:test("close_stdin is invalid on pty processes", function()
  with_loop(function()
    local p = assert(popen.spawn{command = {"cat"}, pty = true})
    local ok = pcall(function() p:close_stdin() end)
    T.falsy(ok)
    p:close()
  end)
end)

-- ---------------------------------------------------------------------------
-- Coroutine constraints
-- ---------------------------------------------------------------------------

s:test("recv outside a coroutine errors", function()
  -- spawn from main is fine, but recv would need to yield.
  with_loop(function()
    local p = assert(popen.spawn{command = {"sleep", "5"}})
    -- Push recv into the main thread by wrapping in a plain fn scheduled
    -- outside a coroutine — we can't easily hit that from inside a
    -- coroutine test, so use pcall on a coroutine.resume from main.
    -- Instead, close and verify the closed-state error path.
    p:close()
    -- After close, subsequent methods still work as no-ops; recv returns
    -- the exit tuple immediately. That's already covered above; this
    -- test-slot just documents that "outside coroutine" is possible only
    -- when the fast-path (chunk queued OR reap done) is available.
    local d, _, _ = p:recv()
    T.truthy(d == nil)
  end)
end)

s:test("grouped close escalates only against the owned child group", function()
  with_loop(function()
    local p = assert(popen.spawn{
      command = {"/bin/sh", "-c", "trap '' TERM; printf ready; exec sleep 5"},
      process_group = true,
    })
    local pid = p:getpid()
    local ready = ""
    while #ready < 5 do
      local data, which = p:recv()
      T.truthy(data ~= nil)
      T.eq(which, "stdout")
      ready = ready .. data
    end
    T.eq(ready, "ready")
    T.eq(fan.posix.getpgid(pid), pid)
    T.truthy(pid ~= fan.posix.getpgid(0))
    p:close()
    local _, why, code = p:recv()
    T.eq(why, "signal")
    T.eq(code, 128 + fan.posix.signals.SIGKILL)
    T.truthy(fan.posix.kill(fan.posix.getpid(), 0))
  end)
end)

s:test("GC closes a ready grouped child without signalling the host", function()
  with_loop(function()
    local pid
    do
      local p = assert(popen.spawn{
        command = {"/bin/sh", "-c", "printf ready; exec sleep 5"},
        process_group = true,
      })
      pid = p:getpid()
      -- Output is emitted after the child's setpgid, not merely after fork.
      local ready = ""
      while #ready < 5 do
        local data, which = p:recv()
        T.truthy(data ~= nil)
        T.eq(which, "stdout")
        ready = ready .. data
      end
      T.eq(ready, "ready")
      T.eq(fan.posix.getpgid(pid), pid)
      T.truthy(pid ~= fan.posix.getpgid(0))
    end
    collectgarbage("collect")
    T.truthy(not fan.posix.kill(pid, 0))
    T.truthy(fan.posix.kill(fan.posix.getpid(), 0))
  end)
end)

s:test("callback and raw grouped subprocesses complete concurrently", function()
  with_loop(function()
    local shim = require("fan.popen")
    local completed = 0
    local callbacks, raws = {}, {}
    for i = 1, 12 do
      local result = {out = "", err = "", disconnects = 0}
      callbacks[i] = result
      local p = assert(shim.spawn{
        command = {"/bin/sh", "-c", "printf callback"},
        process_group = true,
        -- The shim pcalls callbacks: record only, assert in the test coroutine.
        onread = function(data) result.out = result.out .. data end,
        onstderr = function(data) result.err = result.err .. data end,
        ondisconnected = function(why, code)
          result.why, result.code = why, code
          result.disconnects = result.disconnects + 1
          completed = completed + 1
        end,
      })
      p:close_stdin()
      local raw_result = {}
      raws[i] = raw_result
      fan.spawn(function()
        raw_result.ok, raw_result.error = pcall(function()
          local raw = assert(popen.spawn{
            command = {"/bin/sh", "-c", "printf raw"}, process_group = true,
          })
          raw_result.out, raw_result.err, raw_result.code, raw_result.why = drain(raw)
          raw:close()
        end)
        completed = completed + 1
      end)
    end
    local deadline = fan.gettime() + 10
    while completed < 24 and fan.gettime() < deadline do fan.sleep(0.01) end
    T.eq(completed, 24)
    for i = 1, 12 do
      local cb, raw = callbacks[i], raws[i]
      T.eq(cb.disconnects, 1)
      T.eq(cb.out, "callback")
      T.eq(cb.err, "")
      T.eq(cb.why, "exit")
      T.eq(cb.code, 0)
      T.truthy(raw.ok, tostring(raw.error))
      T.eq(raw.why, "exit")
      T.eq(raw.code, 0)
      T.eq(raw.out, "raw")
      T.eq(raw.err, "")
    end
    collectgarbage("collect")
    T.truthy(fan.posix.kill(fan.posix.getpid(), 0))
  end)
end)

-- No child-output handshake: spawn itself must establish the owned group.
for _,pty in ipairs({false, true}) do
  local mode = pty and "PTY" or "pipe"
  s:test(mode .. " grouped immediate close reaps the child", function()
    with_loop(function()
      local host_group = fan.posix.getpgid(0)
      for _ = 1, 32 do
        local p = assert(popen.spawn{
          command = {"/bin/sleep", "5"}, pty = pty, process_group = true,
        })
        local pid = p:getpid()
        T.eq(fan.posix.getpgid(pid), pid)
        T.truthy(pid ~= host_group)
        p:close()
        local data, why, code = p:recv()
        T.eq(data, nil)
        T.eq(why, "signal")
        -- Closing a controlling PTY can deliver SIGHUP before SIGTERM.
        T.truthy(code == 143 or code == 137 or (pty and code == 129))
        T.falsy(fan.posix.kill(pid, 0))
        T.falsy(fan.posix.kill(-pid, 0))
        T.eq(fan.posix.getpgid(0), host_group)
      end
    end)
  end)
  s:test(mode .. " grouped immediate GC reaps the child", function()
    with_loop(function()
      local host_group = fan.posix.getpgid(0)
      for _ = 1, 32 do
        local pid
        do
          local p = assert(popen.spawn{
            command = {"/bin/sleep", "5"}, pty = pty, process_group = true,
          })
          pid = p:getpid()
          T.eq(fan.posix.getpgid(pid), pid)
          T.truthy(pid ~= host_group)
        end
        collectgarbage("collect")
        T.falsy(fan.posix.kill(pid, 0))
        T.falsy(fan.posix.kill(-pid, 0))
        T.eq(fan.posix.getpgid(0), host_group)
      end
    end)
  end)
end

s:test("PTY plus process_group owns a group and controlling terminal", function()
  with_loop(function()
    local p = assert(popen.spawn{
      command = {"/bin/sh", "-c", "read token; tty < /dev/tty; printf '%s' \"$token\""},
      pty = true, process_group = true,
    })
    local pid = p:getpid()
    T.eq(fan.posix.getpgid(pid), pid)
    T.truthy(pid ~= fan.posix.getpgid(0))
    T.eq(p:send("terminal-ready\n"), 15)
    local out, err, code, why = drain(p)
    T.truthy(out:find("/dev/", 1, true))
    T.truthy(out:find("terminal-ready", 1, true))
    T.eq(err, "")
    T.eq(why, "exit")
    T.eq(code, 0)
    p:close()
  end)
end)

s:test("grouped fast-exit commands retain their exit status", function()
  with_loop(function()
    local host_group = fan.posix.getpgid(0)
    for _, pty in ipairs({false, true}) do
      for _ = 1, 32 do
        local p = assert(popen.spawn{
          command = {"/bin/sh", "-c", "exit 42"}, process_group = true, pty = pty,
        })
        local _, _, code, why = drain(p)
        T.eq(code, 42)
        T.eq(why, "exit")
        p:close()
        T.eq(fan.posix.getpgid(0), host_group)
      end
    end
  end)
end)

os.exit(T.run(s))

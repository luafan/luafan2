/* fan.popen parked recv must be woken when close tears down its events. */
#include "test_framework.h"
#include "../../../src/luafan.h"

#include <lua.h>
#include <lauxlib.h>
#include <lualib.h>

TEST_CASE(t_popen_pending_close)
{
    lua_State *L = luaL_newstate();
    TEST_ASSERT_NOT_NULL(L);
    luaL_openlibs(L);
    luaL_requiref(L, "fan", luaopen_fan, 1);
    lua_pop(L, 1);

    const char *script =
        "local p = assert(fan.popen.spawn{command={'sh','-c','sleep 2'}, capture_stderr=true}) "
        "local co = coroutine.create(function() "
        "  local value, reason = p:recv() "
        "  assert(value == nil) "
        "  assert(reason == 'closed', reason) "
        "end) "
        "local ok, err = coroutine.resume(co) "
        "assert(ok, err) "
        "assert(coroutine.status(co) == 'suspended') "
        "p:close() "
        "assert(coroutine.status(co) == 'dead')";

    TEST_ASSERT_EQ(luaL_dostring(L, script), LUA_OK);
    lua_close(L);
}

static const test_case_t cases[] = {
    {"popen_pending_close", t_popen_pending_close},
};

const test_suite_t popen_pending_teardown_suite = {
    .name = "popen_pending_teardown",
    .cases = cases,
    .count = (int)(sizeof(cases) / sizeof(cases[0])),
};

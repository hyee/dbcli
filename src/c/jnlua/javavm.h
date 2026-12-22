#ifndef JNLUA_JAVAVM_INCLUDED
#define JNLUA_JAVAVM_INCLUDED

#include <lua.h>

#define JNLUA_VM_CLOSED "jnlua.vm.closed"

LUALIB_API int luaopen_javavm (lua_State *L);

#endif

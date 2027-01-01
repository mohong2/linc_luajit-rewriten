#include "./hxcpp.h"
#include <hx/CFFI.h>
#include <new>

#include "linc_lua.h"
#include "lua.hpp"

namespace linc {
	namespace lua {
		::String version() {
			return ::String(LUA_VERSION);
		}

		::String versionJIT() {
			return ::String(LUAJIT_VERSION);
		}

		::String tostring(lua_State *l, int v) {
			return ::String(lua_tostring(l, v));
		}

		::String tolstring(lua_State *l, int v, size_t *len) {
			return ::String(lua_tolstring(l, v, len));
		}

		::cpp::Function<int(lua_State *)> tocfunction(lua_State *l, int i) {
			return (::cpp::Function<int(lua_State *)>) lua_tocfunction(l, i);
		}

		void pushcclosure(lua_State *l, ::cpp::Function<int(lua_State *)> fn, int n) {
			lua_pushcclosure(l, (lua_CFunction)fn, n);
		}

		void pushcfunction(lua_State *l, ::cpp::Function<int(lua_State *)> fn) {
			lua_pushcfunction(l, (lua_CFunction)fn);
		}

		::String _typename(lua_State *l, int v) {
			return ::String(lua_typename(l, v));
		}

		int getstack(lua_State *l, int level, Dynamic ar) {
			lua_Debug dbg;
			int ret = lua_getstack(l, level, &dbg);
			ar->__FieldRef(HX_CSTRING("i_ci")) = (int)dbg.i_ci;
			return ret;
		}

		int getinfo(lua_State *l, const char *what, Dynamic ar) {
			lua_Debug dbg;
			dbg.i_ci = ar->__FieldRef(HX_CSTRING("i_ci"));
			int ret = lua_getinfo(l, what, &dbg);

			if (strchr(what, 'S')) {
				if (dbg.source != nullptr) {
					ar->__FieldRef(HX_CSTRING("source")) = ::String(dbg.source);
				}
				if (dbg.short_src[0] != '\0') {
					ar->__FieldRef(HX_CSTRING("short_src")) = ::String(dbg.short_src);
				}
				if (dbg.linedefined != 0) {
					ar->__FieldRef(HX_CSTRING("linedefined")) = (int)dbg.linedefined;
				}
				if (dbg.lastlinedefined != 0) {
					ar->__FieldRef(HX_CSTRING("lastlinedefined")) = (int)dbg.lastlinedefined;
				}
				if (dbg.what != nullptr) {
					ar->__FieldRef(HX_CSTRING("what")) = ::String(dbg.what);
				}
			}

			if (strchr(what, 'n')) {
				if (dbg.name != nullptr) {
					ar->__FieldRef(HX_CSTRING("name")) = ::String(dbg.name);
				}
				if (dbg.namewhat != nullptr) {
					ar->__FieldRef(HX_CSTRING("namewhat")) = ::String(dbg.namewhat);
				}
			}

			if (strchr(what, 'l')) {
				if (dbg.currentline != 0) {
					ar->__FieldRef(HX_CSTRING("currentline")) = (int)dbg.currentline;
				}
			}

			if (strchr(what, 'u')) {
				if (dbg.nups != 0) {
					ar->__FieldRef(HX_CSTRING("nups")) = (int)dbg.nups;
				}
			}

			return ret;
		}
	}

	namespace lual {
		::String checklstring(lua_State *l, int numArg, size_t *len) {
			return ::String(luaL_checklstring(l, numArg, len));
		}

		::String optlstring(lua_State *l, int numArg, const char *def, size_t *len) {
			return ::String(luaL_optlstring(l, numArg, def, len));
		}

		::String prepbuffer(luaL_Buffer *B) {
			return ::String(luaL_prepbuffer(B));
		}

		::String gsub(lua_State *l, const char *s, const char *p, const char *r) {
			return ::String(luaL_gsub(l, s, p, r));
		}

		::String findtable(lua_State *l, int idx, const char *fname, int szhint) {
			return ::String(luaL_findtable(l, idx, fname, szhint));
		}

		::String checkstring(lua_State *l, int n) {
			return ::String(luaL_checkstring(l, n));
		}

		::String optstring(lua_State *l, int n, const char *d) {
			return ::String(luaL_optstring(l, n, d));
		}

		void error(lua_State *l, const char *fmt) {
			// luaL_error() treats its second argument as a printf format string. Passing the
			// message straight through mis-parsed '%' in script error text (e.g. a callback
			// error mentioning '100%') and read a bogus vararg; forward it as data instead.
			// luaL_error 第二参是 printf 格式串；错误文案里的 % 会被误解析甚至读垃圾变参。
			luaL_error(l, "%s", fmt);
		}

		::String ltypename(lua_State *l, int idx) {
			return ::String(luaL_typename(l, idx));
		}
	}

	namespace callbacks {
		static luaCallbackFN event_fn = 0;

		static int luaCallback(lua_State *l) {
			// Upvalue 1 is a userdata holding the callback name as a ::String made permanent at
			// registration time (String::createPermanent). Its characters live outside the GC
			// heap and its hash is baked in, so each callback no longer copies the Lua string
			// into a fresh GC String (which also re-ran the UTF-8 scan and hash on lookup).
			// Upvalue 1 存注册时构造好的永久 Haxe String，回调热路径不再每次复制/分配字符串。
			::String *name = static_cast<::String *>(lua_touserdata(l, lua_upvalueindex(1)));
			return event_fn(l, *name);
		}

		void set_callbacks_function(luaCallbackFN fn) {
			event_fn = fn;
		}

		void add_callback_function(lua_State *l, const char *name) {
			// Make the Haxe String permanent once: createPermanent() dedups by content in
			// hxcpp's rooted permanent-string set, so repeated registrations (every mod script
			// re-registers the same names) reuse the same buffer and never leak GC memory.
			// The userdata only owns the small ::String view; Lua frees it with the closure.
			// 注册时构造一次永久 String（按内容去重、由 hxcpp 永久集合保活），userdata 只放视图。
			::String permanent = ::String::createPermanent(name, -1);
			void *slot = lua_newuserdata(l, sizeof(::String));
			// hxcpp's String only defines a placement `operator new`, no matching placement
			// delete; MSVC therefore warns C4291 even though String's constructor cannot throw
			// (it just stores two fields). The userdata is owned by Lua, so nothing leaks.
#ifdef _MSC_VER
#pragma warning( push )
#pragma warning( disable : 4291 )
#endif
			new (slot) ::String(permanent);
#ifdef _MSC_VER
#pragma warning( pop )
#endif
			lua_pushcclosure(l, luaCallback, 1);
			lua_setglobal(l, name);
		}

		void remove_callback_function(lua_State *l, const char *name) {
			lua_pushnil(l);
			lua_setglobal(l, name);
		}
	}
}

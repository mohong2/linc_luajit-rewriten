package llua;

import llua.State;
import llua.Lua;
import llua.LuaL;
import haxe.DynamicAccess;

class Convert {
	public static var enableUnsupportedTraces = true;

	public static function fromLua(l:State, v:Int):Any {
		var ret:Any = null;
		var luaType = Lua.type(l, v);
		switch (luaType) {
			case Lua.LUA_TNIL:
				ret = null;
			case Lua.LUA_TBOOLEAN:
				ret = Lua.toboolean(l, v);
			case Lua.LUA_TNUMBER:
				ret = Lua.tonumber(l, v);
			case Lua.LUA_TSTRING:
				ret = Lua.tostring(l, v);
			case Lua.LUA_TTABLE:
				ret = toHaxeObj(l, v);
			case Lua.LUA_TFUNCTION:
				// luaL_ref 会弹掉栈顶，所以先压一份副本再取引用 —— fromLua 必须「进多少出多少」。
				// 以前这里吃掉一个槽，导致每个调用点都得自己推导「这次到底弹没弹」，
				// 推导错了就是永久性的栈漂移（top 越跑越低，最后写到栈数组前面去）。
				// English: luaL_ref pops, so push a copy first. fromLua must be
				// stack-neutral; otherwise every call site has to re-derive that rule,
				// and any mistake becomes permanent stack drift.
				Lua.pushvalue(l, v);
				ret = new LuaCallback(l, LuaL.ref(l, Lua.LUA_REGISTRYINDEX));
			/*case Lua.LUA_TUSERDATA:
				case Lua.LUA_TLIGHTUSERDATA:
				case Lua.LUA_TTHREAD: */
			default:
				if (enableUnsupportedTraces)
					trace('Lua value "$v" of type "$luaType" not supported!');
				ret = null;
		}
		return ret;
	}

	/**
	 * fromLua 的内联版：nil/bool/number/string/table/function 六个分支与 fromLua 逐条相同，
	 * 只有 unsupported 类型（userdata/thread/lightuserdata…）回落 fromLua 以保留
	 * enableUnsupportedTraces 的 trace 文案与次数。toHaxeObj 转换表值时用它在调用点
	 * 展开（省掉每个值一次 Haxe 调用/栈帧）；栈平衡与 fromLua 一致：table 递归自身
	 * 栈中性，function 仍是 pushvalue + luaL_ref（进多少出多少）。
	 * English: inline copy of fromLua's six common branches (same stack discipline);
	 * only unsupported Lua types fall back to fromLua so its trace stays identical.
	 */
	static inline function fromLuaFast(l:State, v:Int):Any {
		switch (Lua.type(l, v)) {
			case Lua.LUA_TNIL:
				return null;
			case Lua.LUA_TBOOLEAN:
				return Lua.toboolean(l, v);
			case Lua.LUA_TNUMBER:
				return Lua.tonumber(l, v);
			case Lua.LUA_TSTRING:
				return Lua.tostring(l, v);
			case Lua.LUA_TTABLE:
				return toHaxeObj(l, v);
			case Lua.LUA_TFUNCTION:
				Lua.pushvalue(l, v);
				return new LuaCallback(l, LuaL.ref(l, Lua.LUA_REGISTRYINDEX));
			default:
				return fromLua(l, v);
		}
	}

	/**
	 * 压入一个 Lua 值并返回 true（与旧实现一致，返回值恒为 true）。
	 * cpp 上标量（null/Int/Float/Bool/String）走 tryPushScalar 快路径，其余走
	 * toLuaByType 的原 Type.typeof 分支。
	 */
	public static function toLua(l:State, val:Any):Bool {
		pushValue(l, val);
		return true;
	}

	/**
	 * 原 toLua 的 Type.typeof 分派（分支/顺序/trace 文案逐字保留），作为非标量回落。
	 * StringMap 分支走 stringMapToLua 的 cpp 快路径；ObjectMap 分支保持原 mapToLua 路径。
	 */
	static function toLuaByType(l:State, val:Any):Void {
		switch (Type.typeof(val)) {
			case Type.ValueType.TNull:
				Lua.pushnil(l);
			case Type.ValueType.TBool:
				Lua.pushboolean(l, val);
			case Type.ValueType.TInt:
				Lua.pushinteger(l, cast(val, Int));
			case Type.ValueType.TFloat:
				Lua.pushnumber(l, val);
			case Type.ValueType.TClass(String):
				Lua.pushstring(l, cast(val, String));
			case Type.ValueType.TClass(Array):
				arrayToLua(l, val);
			case Type.ValueType.TClass(haxe.ds.StringMap):
				stringMapToLua(l, cast val);
			case Type.ValueType.TClass(haxe.ds.ObjectMap):
				mapToLua(l, val);
			case Type.ValueType.TObject:
				objectToLua(l, val);
			default:
				if (enableUnsupportedTraces)
					trace('Haxe value "$val" of type "${Type.typeof(val)}" not supported!');
				Lua.pushnil(l);  // Push nil to prevent garbage values on Lua stack
		}
	}

	/**
	 * cpp 快路径：直接读 hxcpp 的 Dynamic::__GetType()，与 std/cpp/_std/Type.hx 的
	 * typeof 映射逐条对应：
	 *   mPtr == null / vtNull(0) -> TNull  -> lua_pushnil
	 *   vtInt(0xFF)               -> TInt   -> lua_pushinteger(cast(val, Int))
	 *   vtFloat(1)                -> TFloat -> lua_pushnumber(val)
	 *   vtBool(2)                 -> TBool  -> lua_pushboolean(val)
	 *   vtString(3)               -> TClass(String) -> lua_pushstring(cast(val, String))
	 * Type.typeof 对 vtString 走 default 分支 TClass(v.__GetClass())，每次还会分配一个
	 * ValueType 枚举对象；快路径同时省掉 Type.typeof 这次 Haxe 调用和该枚举分配。
	 * 其余 vt*（对象/数组/Map/函数/枚举/Class/Int64/其它）返回 false 回落原逻辑。
	 * 常数取自 hxcpp 的 hxObjectType（hx/Object.h）；hxcpp 升级若改值需同步。
	 */
	#if cpp
	static inline function tryPushScalar(l:State, val:Any):Bool {
		var vt:Int = untyped __cpp__("(({0}).mPtr ? ({0}).mPtr->__GetType() : 0)", val);
		var handled:Bool = true;
		switch (vt) {
			case 0: // null（mPtr 为空时上面直接给 0；非空对象的 __GetType() 不会是 0）
				Lua.pushnil(l);
			case 0xFF: // vtInt
				Lua.pushinteger(l, cast(val, Int));
			case 1: // vtFloat
				Lua.pushnumber(l, val);
			case 2: // vtBool
				Lua.pushboolean(l, val);
			case 3: // vtString
				Lua.pushstring(l, cast(val, String));
			default:
				handled = false;
		}
		return handled;
	}
	#end

	/** 压入一个值：cpp 标量内联快路径，其余回落 toLuaByType（toLua 与嵌套转换共用）。 */
	static inline function pushValue(l:State, val:Any):Void {
		#if cpp
		if (!tryPushScalar(l, val))
			toLuaByType(l, val);
		#else
		toLuaByType(l, val);
		#end
	}

	public static inline function arrayToLua(l:State, arr:Array<Any>) {
		var size:Int = arr.length;
		Lua.createtable(l, size, 0);

		for (i in 0...size) {
			// 新表、无元表：rawseti(i+1) 与 pushnumber(i+1)+settable 写入同一个槽位（1-based
			// 索引语义不变），省一次 lua_pushnumber 和 lua_settable 的双值弹栈/元方法检查。
			// 元素值走 pushValue：标量在调用点内联，不再每个元素一次 Haxe 调用。
			pushValue(l, arr[i]);
			Lua.rawseti(l, -2, i + 1);
		}
	}

	/**
	 * StringMap -> Lua table 的 cpp 快路径。旧实现的两个 for 都是通过 Map 抽象迭代：
	 * `for (n in res)` 生成 iterator()（__string_hash_values 复制一份 values 数组）+
	 * 每项动态 hasNext/next；`for (index => val in res)` 生成 keys()（再复制一份 keys
	 * 数组）+ 每项动态 hasNext/next + IMap.get + Std.string，全是 Haxe 调用/动态派发。
	 * 这里只取一次 keys 数组（同一个 __string_hash_keys(h)，顺序与旧 keys() 完全一致），
	 * tLen 用 keys.length（等于旧代码数出来的条目数），值用同一个
	 * __string_hash_get(h, key)（即 StringMap.get）取得；h 字段与 Lua_helper.mapGet 同源。
	 * 写入顺序（同 keys 数组顺序）与每项的键/值都与旧实现相同。
	 */
	static inline function stringMapToLua(l:State, res:haxe.ds.StringMap<Dynamic>):Void {
		#if cpp
		var keys:Array<String> = untyped __cpp__("::__string_hash_keys(({0})->h)", res);
		var tLen:Int = keys.length;
		Lua.createtable(l, tLen, 0);
		for (i in 0...tLen) {
			var key:String = keys[i];
			var val:Dynamic = untyped __cpp__("::__string_hash_get(({0})->h, {1})", res, key);
			pushValue(l, val);
			// 旧代码键是 Std.string(index)：String 的 toString 就是自身，null 变 "null"。
			// setfield(-2) 等价于 pushstring(key)+settable(-3)（新表无元表、字符串键）。
			Lua.setfield(l, -2, key == null ? "null" : key);
		}
		#else
		var tLen = 0;
		for (n in res)
			tLen++;
		Lua.createtable(l, tLen, 0);
		for (index => val in res) {
			Lua.pushstring(l, Std.string(index));
			pushValue(l, val);
			Lua.settable(l, -3);
		}
		#end
	}

	static inline function mapToLua(l:State, res:Map<String, Dynamic>) {
		var tLen = 0;
		for (n in res)
			tLen++;
		Lua.createtable(l, tLen, 0);
		for (index => val in res) {
			Lua.pushstring(l, Std.string(index));
			pushValue(l, val);
			Lua.settable(l, -3);
		}
	}

	static inline function objectToLua(l:State, res:Any) {
		// Reflect.fields(res) 只调一次（旧代码为长度和循环各调一次，每次都会 new 一个字段名数组）。
		var fields:Array<String> = Reflect.fields(res);
		Lua.createtable(l, fields.length, 0);
		for (n in fields) {
			#if cpp
			// Reflect.field(res, n) 的内联：res == null ? null : res->__Field(n, hx::paccNever)。
			// 字段列表非空时 res 必非 null（Reflect.fields(null) 返回空数组）。
			// 注意必须整条调用写进 __cpp__：hxcpp 的 __Field 第二参是 hx::PropertyAccess 枚举，
			// 若让 Haxe 把它包成 Dynamic 临时变量会生成 Dynamic→枚举 的隐式转换（C++ 不合法）。
			var val:Any = untyped __cpp__("({0})->__Field({1}, ::hx::paccNever)", res, n);
			#else
			var val:Any = Reflect.field(res, n);
			#end
			pushValue(l, val);
			Lua.setfield(l, -2, n);
		}
	}

	#if cpp
	/** Reflect.setField(o, k, v) 的内联：o.__SetField(k, v, hx::paccNever)（o 非 null）。 */
	static inline function setAnonField(o:Any, k:String, v:Any):Void {
		// 整条调用写成 __cpp__：原因同上（__SetField 的第三参是 hx::PropertyAccess 枚举）。
		untyped __cpp__("({0})->__SetField({1}, {2}, ::hx::paccNever)", o, k, v);
	}
	#end

	/**
	 * Lua table -> Haxe Array 或无类型对象（第一遍发现键全为非负 Integer 值时按数组规则，索引 = 键 - 1）。
	 * 逻辑与旧实现逐条相同，但每个表的三次 loopTable(closure) 改为直接循环：不再为每次
	 * 转换分配 2~3 个 Haxe 闭包（LocalFunc + 捕获的 count/array/v 盒数组），也不再每项
	 * 调用一次闭包。两遍/三遍扫描的 key 顺序、每项的 Lua.type/tonumber/fromLua 调用、
	 * 弹出 1 个值的时机都与 loopTable 完全一致；loopTable 本身仍公开、行为不变。
	 */
	static function toHaxeObj(l, i:Int):Any {
		var count = 0;
		var array = true;
		// 与 loopTable 的 `v < 0 ? v - 1 : v` 相同：相对索引在 pushnil 后要再减 1。
		var tableIdx:Int = i < 0 ? i - 1 : i;

		Lua.pushnil(l);
		while (Lua.next(l, tableIdx) != 0) {
			if (array) {
				if (Lua.type(l, -2) != Lua.LUA_TNUMBER)
					array = false;
				else {
					var index = Lua.tonumber(l, -2);
					if (index < 0 || Std.int(index) != index)
						array = false;
				}
			}
			count++;
			Lua.pop(l, 1);
		}

		if (count == 0) {
			return {};
		} else if (array) {
			var v = [];
			Lua.pushnil(l);
			while (Lua.next(l, tableIdx) != 0) {
				var index = Std.int(Lua.tonumber(l, -2)) - 1;
				v[index] = fromLuaFast(l, -1);
				Lua.pop(l, 1);
			}
			return cast v;
		} else {
			#if cpp
			var v:Any = {};
			#else
			var v:DynamicAccess<Any> = {};
			#end
			Lua.pushnil(l);
			while (Lua.next(l, tableIdx) != 0) {
				switch Lua.type(l, -2) {
					case t if (t == Lua.LUA_TSTRING):
						#if cpp
						setAnonField(v, Lua.tostring(l, -2), fromLuaFast(l, -1));
						#else
						v.set(Lua.tostring(l, -2), fromLuaFast(l, -1));
						#end
					case t if (t == Lua.LUA_TNUMBER):
						#if cpp
						setAnonField(v, Std.string(Lua.tonumber(l, -2)), fromLuaFast(l, -1));
						#else
						v.set(Std.string(Lua.tonumber(l, -2)), fromLuaFast(l, -1));
						#end
				}
				Lua.pop(l, 1);
			}
			return v;
		}
	}

	public static function loopTable(l:State, v:Int, body:Void->Void):Void {
		Lua.pushnil(l);
		while (Lua.next(l, v < 0 ? v - 1 : v) != 0) {
			body();
			Lua.pop(l, 1);
		}
	}
}

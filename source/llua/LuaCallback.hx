package llua;

class LuaCallback {
	private var l:State;
	public var ref(default, null):Int;

	public function new(lua:State, ref:Int) {
		this.l = lua;
		this.ref = ref;
	}

	public function call(args:Array<Dynamic> = null) {
		Lua.rawgeti(l, Lua.LUA_REGISTRYINDEX, this.ref);
		if (Lua.isfunction(l, -1)) {
			// 不再为无参数调用 new 一个空数组：nargs 等价于原来的 args.length（null 视为 0）。
			// 参数压栈仍走 Convert.toLua（标量快路径已内联在 toLua 里），错误文案/pcall/弹栈不变。
			var nargs:Int = 0;
			if (args != null) {
				nargs = args.length;
				for (arg in args)
					Convert.toLua(l, arg);
			}
			var status:Int = Lua.pcall(l, nargs, 0, 0);
			if (status != Lua.LUA_OK) {
				var err:String = Lua.tostring(l, -1);
				Lua.pop(l, 1);
				if (err == null || err == "")
					switch (status) {
						case Lua.LUA_ERRRUN:
							err = "Runtime Error";
						case Lua.LUA_ERRMEM:
							err = "Memory Allocation Error";
						case Lua.LUA_ERRERR:
							err = "Critical Error";
						default:
							err = "Unknown Error";
					}
				trace("Error on callback: " + err);
			}
		}
	}

	public function dispose() {
		LuaL.unref(l, Lua.LUA_REGISTRYINDEX, ref);
	}
}

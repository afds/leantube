package quickjs

import "core:c"
import "core:strings"

when ODIN_PLATFORM_SUBTARGET == .Android {
	foreign import lib "system:qjs"
} else when ODIN_OS == .Linux && ODIN_ARCH == .arm32 {
	foreign import lib "system:qjs"
} else when ODIN_OS == .Linux && ODIN_ARCH == .amd64 {
	when !#exists("linux/libqjs.a") {
		#panic("missing vendor/quickjs/linux/libqjs.a; run just check or scripts/build-quickjs.sh")
	}
	foreign import lib "linux/libqjs.a"
} else when ODIN_OS == .Linux && ODIN_ARCH == .arm64 {
	when !#exists("linux-arm64/libqjs.a") {
		#panic("missing vendor/quickjs/linux-arm64/libqjs.a; run just build arm64")
	}
	foreign import lib "linux-arm64/libqjs.a"
} else {
	#panic("LeanTube QuickJS bindings target Linux amd64/arm64/arm32 and Android")
}

Runtime :: struct {}
Context :: struct {}

Tag :: enum i32 {
	First             = -9,
	Big_Int           = -9,
	Symbol            = -8,
	String            = -7,
	String_Rope       = -6,
	Module            = -3,
	Function_Bytecode = -2,
	Object            = -1,
	Int               = 0,
	Bool              = 1,
	Null              = 2,
	Undefined         = 3,
	Uninitialized     = 4,
	Catch_Offset      = 5,
	Exception         = 6,
	Short_Big_Int     = 7,
	Float64           = 8,
}

EVAL_TYPE_GLOBAL :: c.int(0)

// quickjs-ng enables JS_NAN_BOXING on 32-bit targets (INTPTR_MAX < INT64_MAX).
when size_of(rawptr) == 4 {
	Value :: distinct u64

	value_tag :: proc "contextless" (v: Value) -> i32 {
		return i32(u64(v) >> 32)
	}

	undefined :: proc "contextless" () -> Value {
		return Value(u64(u32(Tag.Undefined)) << 32)
	}
} else {
	Value_Union :: struct #raw_union {
		uint64:        u64,
		float64:       f64,
		ptr:           rawptr,
		short_big_int: i32,
	}

	Value :: struct {
		u:   Value_Union,
		tag: i64,
	}

	value_tag :: proc "contextless" (v: Value) -> i32 {
		return i32(v.tag)
	}

	undefined :: proc "contextless" () -> Value {
		return Value{tag = i64(Tag.Undefined)}
	}
}

Interrupt_Handler :: #type proc "c" (rt: ^Runtime, opaque: rawptr) -> c.int

@(default_calling_convention = "c", link_prefix = "JS_")
foreign lib {
	NewRuntime :: proc() -> ^Runtime ---
	FreeRuntime :: proc(rt: ^Runtime) ---
	SetMemoryLimit :: proc(rt: ^Runtime, limit: c.size_t) ---
	SetMaxStackSize :: proc(rt: ^Runtime, stack_size: c.size_t) ---
	UpdateStackTop :: proc(rt: ^Runtime) ---
	RunGC :: proc(rt: ^Runtime) ---
	SetInterruptHandler :: proc(rt: ^Runtime, cb: Interrupt_Handler, opaque: rawptr) ---

	NewContext :: proc(rt: ^Runtime) -> ^Context ---
	FreeContext :: proc(ctx: ^Context) ---

	Eval :: proc(ctx: ^Context, input: [^]u8, input_len: c.size_t, filename: cstring, eval_flags: c.int) -> Value ---
	Call :: proc(ctx: ^Context, func_obj: Value, this_obj: Value, argc: c.int, argv: [^]Value) -> Value ---
	GetGlobalObject :: proc(ctx: ^Context) -> Value ---
	GetPropertyStr :: proc(ctx: ^Context, this_obj: Value, prop: cstring) -> Value ---

	NewStringLen :: proc(ctx: ^Context, str: [^]u8, len: c.size_t) -> Value ---
	ToCStringLen2 :: proc(ctx: ^Context, plen: ^c.size_t, val: Value, cesu8: c.bool) -> [^]u8 ---
	FreeCString :: proc(ctx: ^Context, ptr: [^]u8) ---

	FreeValue :: proc(ctx: ^Context, v: Value) ---
	GetException :: proc(ctx: ^Context) -> Value ---
}

is_exception :: proc "contextless" (v: Value) -> bool {
	return value_tag(v) == i32(Tag.Exception)
}

// JS_Eval requires a NUL-terminated buffer even though input_len is passed.
eval :: proc(
	ctx: ^Context,
	code: string,
	filename: cstring = "<eval>",
	flags: c.int = EVAL_TYPE_GLOBAL,
) -> Value {
	c_code := strings.clone_to_cstring(code)
	defer delete(c_code)
	return Eval(ctx, cast([^]u8)c_code, c.size_t(len(code)), filename, flags)
}

new_string :: proc(ctx: ^Context, s: string) -> Value {
	return NewStringLen(ctx, raw_data(s), c.size_t(len(s)))
}

to_string :: proc(ctx: ^Context, v: Value, allocator := context.allocator) -> (string, bool) {
	length: c.size_t
	ptr := ToCStringLen2(ctx, &length, v, false)
	if ptr == nil {return "", false}
	defer FreeCString(ctx, ptr)
	return strings.clone(string(ptr[:int(length)]), allocator), true
}

exception_string :: proc(ctx: ^Context, allocator := context.allocator) -> string {
	exc := GetException(ctx)
	defer FreeValue(ctx, exc)
	text, ok := to_string(ctx, exc, allocator)
	return ok ? text : ""
}

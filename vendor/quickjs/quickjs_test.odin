#+test
package quickjs

import "core:c"
import "core:testing"

@(test)
eval_es6_and_function_call :: proc(t: ^testing.T) {
	rt := NewRuntime()
	testing.expect(t, rt != nil)
	defer FreeRuntime(rt)

	ctx := NewContext(rt)
	testing.expect(t, ctx != nil)
	defer FreeContext(ctx)

	res := eval(ctx, "function double(x) { return [...x].reverse().join(''); } double('hello')")
	defer FreeValue(ctx, res)
	testing.expect(t, !is_exception(res))

	text, ok := to_string(ctx, res)
	defer delete(text)
	testing.expect(t, ok)
	testing.expect_value(t, text, "olleh")

	global := GetGlobalObject(ctx)
	defer FreeValue(ctx, global)
	fn := GetPropertyStr(ctx, global, "double")
	defer FreeValue(ctx, fn)
	arg := new_string(ctx, "leantube")
	defer FreeValue(ctx, arg)
	argv := [1]Value{arg}
	called := Call(ctx, fn, undefined(), 1, raw_data(argv[:]))
	defer FreeValue(ctx, called)
	testing.expect(t, !is_exception(called))

	called_text, called_ok := to_string(ctx, called)
	defer delete(called_text)
	testing.expect(t, called_ok)
	testing.expect_value(t, called_text, "ebutnael")
}

@(test)
exceptions_and_interrupt_handler :: proc(t: ^testing.T) {
	rt := NewRuntime()
	testing.expect(t, rt != nil)
	defer FreeRuntime(rt)

	ctx := NewContext(rt)
	testing.expect(t, ctx != nil)
	defer FreeContext(ctx)

	bad := eval(ctx, "throw new Error('boom')")
	defer FreeValue(ctx, bad)
	testing.expect(t, is_exception(bad))
	msg := exception_string(ctx)
	defer delete(msg)
	testing.expect_value(t, msg, "Error: boom")

	ticks := 0
	handler :: proc "c" (_: ^Runtime, opaque: rawptr) -> c.int {
		counter := (^int)(opaque)
		counter^ += 1
		return counter^ > 5 ? 1 : 0
	}
	SetInterruptHandler(rt, handler, &ticks)
	defer SetInterruptHandler(rt, nil, nil)

	stuck := eval(ctx, "while (true) {}")
	defer FreeValue(ctx, stuck)
	testing.expect(t, is_exception(stuck))
	testing.expect(t, ticks > 5)
	interrupted := exception_string(ctx)
	defer delete(interrupted)
	testing.expect_value(t, interrupted, "InternalError: interrupted")
}

package model

import "core:encoding/json"

number :: proc(value: json.Value) -> (f64, bool) {
	#partial switch v in value {
	case json.Float:
		return f64(v), true
	case json.Integer:
		return f64(v), true
	}
	return 0, false
}

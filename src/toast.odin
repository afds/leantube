package main

import clay "../vendor/clay"
import sdl "vendor:sdl3"

TOAST_MS :: 3000
toast_until: u64

// Keep the error state after the notification leaves the screen.
show_notice :: proc(message: string) {
	notice = message
	toast_until = sdl.GetTicks() + TOAST_MS
	dirty = true
}

expire_toast :: proc(now: u64) {
	if toast_until == 0 || now < toast_until {return}
	toast_until = 0
	dirty = true
}

toast_layout :: proc() {
	if notice == "" || toast_until == 0 {return}
	portrait := mobile_portrait()
	attach: clay.FloatingAttachPointType = portrait ? .CenterBottom : .RightBottom
	offset_x := portrait ? f32(0) : -(safe_right + scaled(32))
	offset_y := -(safe_bottom + scaled(portrait && browsing ? 104 : 32))
	radius := scaled(14)
	if clay.UI(clay.ID("toast"))(
	{
		layout = {
			sizing = {width = clay.SizingFit({max = min(scaled(720), safe_width() - scaled(48))})},
			padding = clay.PaddingAll(1),
		},
		userData = &POPUP_SHADOW,
		backgroundColor = COLOR_BORDER,
		cornerRadius = clay.CornerRadiusAll(radius),
		floating = {
			attachTo = .Root,
			attachment = {element = attach, parent = attach},
			offset = {offset_x, offset_y},
			zIndex = 20,
			pointerCaptureMode = .Passthrough,
		},
	},
	) {
		if clay.UI()(
		{
			layout = {sizing = {width = clay.SizingGrow({})}, padding = padding(22, 22, 14, 14)},
			backgroundColor = COLOR_SURFACE,
			cornerRadius = clay.CornerRadiusAll(max(0, radius - 1)),
		},
		) {
			label(notice, .Small, COLOR_TEXT, .Words)
		}
	}
}

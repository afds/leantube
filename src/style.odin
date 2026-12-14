package main

import clay "../vendor/clay"

COLOR_BACKGROUND :: clay.Color{0, 0, 0, 255}
COLOR_SURFACE :: clay.Color{28, 28, 28, 255}
COLOR_CONTROL_DIM :: clay.Color{34, 34, 34, 255}
COLOR_CONTROL :: clay.Color{40, 40, 40, 255}
COLOR_HOVER :: clay.Color{48, 48, 48, 255}
COLOR_BORDER :: clay.Color{54, 54, 54, 255}
COLOR_PANEL :: clay.Color{16, 16, 16, 192}
COLOR_BADGE :: clay.Color{0, 0, 0, 220}
COLOR_TRACK :: clay.Color{64, 64, 64, 255}
COLOR_BUFFERED :: clay.Color{144, 144, 144, 255}
COLOR_SPONSOR :: clay.Color{24, 24, 24, 255}
COLOR_TEXT :: clay.Color{240, 240, 240, 255}
COLOR_MUTED :: clay.Color{156, 156, 156, 255}
// Addressable shared palette colors for Clay userData (shadows and icon tints).
POPUP_SHADOW := clay.Color{0, 0, 0, 96}
TINT_DARK := COLOR_BACKGROUND
TINT_MUTED := COLOR_MUTED
TINT_DISABLED := COLOR_TRACK
// Use the warm accent only on focus outlines and progress.
COLOR_ACCENT :: clay.Color{250, 88, 36, 255}

// Darken the page behind a centered popup. Popups use zIndex 11.
modal_scrim :: proc() {
	if clay.UI()(
	{
		layout = {
			sizing = {
				width = clay.SizingFixed(view_width),
				height = clay.SizingFixed(view_height),
			},
		},
		backgroundColor = {0, 0, 0, 160},
		floating = {attachTo = .Root, zIndex = 10},
	},
	) {}
}

modal_close_button :: proc(id: clay.ElementId) {
	size := scaled(mobile_device ? 64 : 48)
	if clay.UI(id)(
	{
		layout = {
			sizing = {width = clay.SizingFixed(size), height = clay.SizingFixed(size)},
			childAlignment = {x = .Center, y = .Center},
		},
		backgroundColor = pointer_hovered(id) ? COLOR_TRACK : COLOR_CONTROL,
		cornerRadius = clay.CornerRadiusAll(size / 2),
	},
	) {
		icon(.Close, mobile_device ? 26 : 22)
	}
}

package main

import ttf "vendor:sdl3/ttf"

CHANNEL_CARD_AVATAR_SIZE :: 64
RAIL_WIDTH_DESKTOP :: u16(128)
RAIL_WIDTH_MOBILE :: u16(100)

// Card geometry is known before layout, so offscreen rows can be omitted.
Grid_Metrics :: struct {
	card_width, text_width: f32,
	padding, cover, gap:    f32,
	card_gap, text_gap:     f32,
	line, channel, meta:    f32,
	leading:                f32,
}

grid_content_margins :: proc() -> (left, right: u16) {
	if mobile_portrait() {return 8, 8}
	if mobile_landscape() {return 12, 16}
	return 32, 48
}

grid_metrics :: proc() -> Grid_Metrics {
	// Rounded like the Clay config values so measured and drawn sizes agree.
	portrait := mobile_portrait()
	mobile_land := mobile_landscape()
	has_channel := catalog.channel.title != ""
	left, right := grid_content_margins()
	rail := portrait ? u16(0) : (mobile_device ? RAIL_WIDTH_MOBILE : RAIL_WIDTH_DESKTOP)
	gap := f32(spacing(16))
	padding := f32(spacing(portrait ? 8 : (mobile_land ? 10 : 12)))
	content := safe_width() - scaled(f32(rail + left + right))
	card_width := max(0, (content - gap * f32(grid_columns - 1)) / f32(grid_columns))
	leading: f32
	if has_channel {
		// Channel header already owns safe_top and sits flush above the scroll viewport.
		leading = f32(spacing(portrait ? 16 : (mobile_land ? 16 : 20)))
	} else if portrait {
		leading = f32(spacing(4))
	} else {
		leading = f32(spacing(mobile_land ? 16 : 32)) + safe_top
	}
	return {
		card_width = card_width,
		text_width = card_width - padding * 2,
		padding    = padding,
		cover      = (card_width - padding * 2) * 9 / 16,
		gap        = gap,
		card_gap   = f32(spacing(12)),
		text_gap   = f32(spacing(4)),
		line       = f32(ttf.GetFontHeight(fonts[.Small])),
		channel    = max(f32(ttf.GetFontHeight(fonts[.Caption])), scaled(CARD_AVATAR_SIZE + 8)),
		meta       = f32(ttf.GetFontHeight(fonts[.Caption])),
		// Scrolls away, but leaves the same first-row inset as the old padding.
		leading    = leading,
	}
}

// A card grows only for what it draws: title lines, channel row and meta text.
card_height :: proc(metrics: Grid_Metrics, shape: Card_Shape) -> f32 {
	if shape.is_channel {
		return metrics.padding * 2 + scaled(CHANNEL_CARD_AVATAR_SIZE)
	}
	height :=
		metrics.padding * 2 + metrics.cover + metrics.card_gap + f32(shape.lines) * metrics.line
	if shape.channel_line {
		height += metrics.text_gap + (shape.channel ? metrics.channel : metrics.meta)
	}
	if shape.meta {height += metrics.text_gap + metrics.meta}
	return height
}

grid_rows :: proc(count, columns: int) -> int {return (count + columns - 1) / max(columns, 1)}

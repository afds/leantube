package main

import clay "../vendor/clay"
import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:text/edit"
import "core:unicode/utf8"
import sdl "vendor:sdl3"
import ttf "vendor:sdl3/ttf"

MAX_RECENT_SEARCHES :: 6
MAX_SEARCH_BYTES :: 512
SEARCH_FONT :: Text_Style.Body
SEARCH_CARET_WIDTH :: f32(1)

search_editing: bool
search_text: strings.Builder
search_editor: edit.State
search_scroll: f32
search_chip_focus := -1
search_visible_chips: int
recent_searches: [dynamic]string
state_directory: string

clear_recent_searches :: proc() {
	for query in recent_searches {delete(query)}
	delete(recent_searches)
	recent_searches = nil
}

record_recent_search :: proc(raw: string) {
	query := strings.trim_space(raw)
	if query == "" || len(query) > MAX_SEARCH_BYTES {return}
	for existing, i in recent_searches {
		if strings.equal_fold(existing, query) {
			delete(existing)
			ordered_remove(&recent_searches, i)
			break
		}
	}
	if len(recent_searches) >= MAX_RECENT_SEARCHES {
		delete(pop(&recent_searches))
	}
	inject_at(&recent_searches, 0, strings.clone(query))
}

@(private = "file")
recent_searches_path :: proc() -> string {
	directory := state_directory
	if directory == "" {directory = auth_directory}
	if directory == "" {directory = app_directory}
	if directory == "" {return ""}
	return fmt.aprintf("%s/recent_searches.json", directory)
}

save_recent_searches :: proc() -> bool {
	path := recent_searches_path()
	if path == "" {return false}
	defer delete(path)
	data, err := json.marshal(recent_searches[:])
	if err != nil {return false}
	defer delete(data)
	return write_atomic_file(path, data)
}

load_recent_searches :: proc() -> bool {
	clear_recent_searches()
	path := recent_searches_path()
	if path == "" {return false}
	defer delete(path)
	data, read_err := os.read_entire_file(path, context.allocator)
	if read_err != nil {return false}
	defer delete(data)
	stored: []string
	defer {
		for query in stored {delete(query)}
		delete(stored)
	}
	if !unmarshal_json(data, &stored) {return false}
	#reverse for query in stored {
		record_recent_search(query)
	}
	return true
}

close_search :: proc() {
	edit.destroy(&search_editor)
	search_editor = {}
	strings.builder_destroy(&search_text)
	search_editing = false
	search_scroll = 0
	search_chip_focus = -1
	search_visible_chips = 0
}

edit_search :: proc(window: ^sdl.Window) {
	if search_editing {return}
	close_channel_sort()
	rail_focus, channel_focus = false, false
	search_chip_focus = -1
	strings.write_string(&search_text, catalog.query)
	edit.init(&search_editor, context.allocator, context.allocator)
	edit.setup_once(&search_editor, &search_text)
	search_editor.translate_by_grapheme = true
	search_editing = true
	if !start_text_input(window) {
		close_search()
		show_notice("Text input unavailable")
	}
	dirty = true
}
finish_search_input :: proc(window: ^sdl.Window) {
	close_search()
	rail_focus = false
	stop_text_input(window)
	dirty = true
}
submit_search :: proc(window: ^sdl.Window, raw: string) {
	query := strings.trim_space(raw)
	if query == "" {return}
	owned := strings.clone(query)
	defer delete(owned)
	record_recent_search(owned)
	_ = save_recent_searches()
	start_search(owned)
	finish_search_input(window)
}
clear_search_input :: proc() {
	if !search_editing {return}
	search_chip_focus = -1
	edit.update_time(&search_editor)
	edit.clear_all(&search_editor)
	search_scroll = 0
	update_text_input()
	dirty = true
}
append_search_text :: proc(text: string) {
	if !search_editing {return}
	search_chip_focus = -1
	lo, hi := edit.sorted_selection(&search_editor)
	if strings.builder_len(search_text) - (hi - lo) + len(text) > MAX_SEARCH_BYTES {return}
	edit.update_time(&search_editor)
	edit.input_text(&search_editor, text)
	update_text_input()
	dirty = true
}
// LG text-model deletion uses byte offsets relative to the current caret.
erase_search_text :: proc(index: i32, length: u32) {
	if !search_editing {return}
	edit.update_time(&search_editor)
	if length == max(u32) {
		edit.clear_all(&search_editor)
	} else if edit.has_selection(&search_editor) {
		edit.selection_delete(&search_editor)
	} else {
		text := strings.to_string(search_text)
		cursor := search_editor.selection[0]
		start := cursor + int(index)
		if start < 0 || start > len(text) || length > u32(len(text) - start) {return}
		end := start + int(length)
		if start < len(text) && !utf8.rune_start(text[start]) {return}
		if end < len(text) && !utf8.rune_start(text[end]) {return}
		edit.remove(&search_editor, start, end)
		cursor -= clamp(cursor - start, 0, end - start)
		search_editor.selection = {cursor, cursor}
	}
	update_text_input()
	dirty = true
}

search_key :: proc(code: sdl.Keycode, window: ^sdl.Window, mods: sdl.Keymod = {}) -> bool {
	ctrl := mods & sdl.KMOD_CTRL != {}
	if ctrl && code == sdl.K_K {
		if search_editing {finish_search_input(window)} else {edit_search(window)}
		return true
	}
	if !search_editing {
		if code == sdl.K_TAB || code == sdl.K_SLASH {
			edit_search(window)
			return true
		}
		return false
	}
	chip_count :=
		search_visible_chips > 0 ? min(search_visible_chips, len(recent_searches)) : len(recent_searches)
	if search_chip_focus >= 0 {
		switch code {
		case sdl.K_UP:
			search_chip_focus = -1
			dirty = true
		case sdl.K_LEFT:
			if search_chip_focus > 0 {search_chip_focus -= 1; dirty = true}
		case sdl.K_RIGHT:
			if search_chip_focus + 1 < chip_count {search_chip_focus += 1; dirty = true}
		case sdl.K_RETURN, sdl.K_KP_ENTER:
			if search_chip_focus < len(recent_searches) {
				submit_search(window, recent_searches[search_chip_focus])
			}
		case sdl.K_ESCAPE, sdl.K_AC_BACK, sdl.K_DOWN:
			finish_search_input(window)
		}
		return true
	}
	shift := mods & sdl.KMOD_SHIFT != {}
	command: edit.Command
	switch code {
	case sdl.K_ESCAPE, sdl.K_AC_BACK:
		finish_search_input(window)
	case sdl.K_DOWN:
		if chip_count > 0 {
			search_chip_focus = 0
			dirty = true
		} else {
			finish_search_input(window)
		}
	case sdl.K_RETURN, sdl.K_KP_ENTER:
		submit_search(window, strings.to_string(search_text))
	case sdl.K_BACKSPACE:
		command = ctrl ? .Delete_Word_Left : .Backspace
	case sdl.K_DELETE:
		command = ctrl ? .Delete_Word_Right : .Delete
	case sdl.K_LEFT:
		command = ctrl ? (shift ? .Select_Word_Left : .Word_Left) : (shift ? .Select_Left : .Left)
	case sdl.K_RIGHT:
		command =
			ctrl ? (shift ? .Select_Word_Right : .Word_Right) : (shift ? .Select_Right : .Right)
	case sdl.K_HOME:
		command = shift ? .Select_Start : .Start
	case sdl.K_END:
		command = shift ? .Select_End : .End
	case sdl.K_A:
		if ctrl {command = .Select_All}
	case sdl.K_Z:
		if ctrl {command = shift ? .Redo : .Undo}
	case sdl.K_Y:
		if ctrl {command = .Redo}
	}
	if command != .None {
		edit.update_time(&search_editor)
		edit.perform_command(&search_editor, command)
		update_text_input()
		dirty = true
	}
	return true
}

// SDL_ttf substring rectangles enclose ink, not insertion boundaries.
// Center stops in the gaps between shaped clusters, not on a letter's edge.
search_text_x :: proc(text: ^ttf.Text, at: int) -> (f32, bool) {
	sub: ttf.SubString
	width: c.int
	if !ttf.GetTextSubString(text, i32(at), &sub) ||
	   !ttf.GetTextSize(text, &width, nil) {return 0, false}
	value := string(cstring(text.text))
	rtl := sub.flags.direction == u8(ttf.Direction.RTL)
	if at <= 0 {return rtl ? f32(width) : 0, true}
	if at >= len(value) {return rtl ? 0 : f32(width), true}
	if at > int(sub.offset) {
		// A ligature can contain more than one editable grapheme.
		before, _, _ := utf8.grapheme_count(value[sub.offset:at])
		count, _, _ := utf8.grapheme_count(value[sub.offset:sub.offset + sub.length])
		fraction := f32(before) / f32(count)
		if rtl {fraction = 1 - fraction}
		return f32(sub.rect.x) + fraction * f32(sub.rect.w), true
	}
	previous: ttf.SubString
	if !ttf.GetPreviousTextSubString(text, sub, &previous) {return 0, false}
	if rtl {return f32(previous.rect.x + sub.rect.x + sub.rect.w) / 2, true}
	return f32(previous.rect.x + previous.rect.w + sub.rect.x) / 2, true
}

search_pointer :: proc(x: f32, extend: bool = false) {
	value := strings.to_string(search_text)
	at := 0
	if value != "" {
		text := ttf.CreateText(nil, fonts[SEARCH_FONT], raw_data(value), c.size_t(len(value)))
		if text == nil {return}
		defer ttf.DestroyText(text)
		box := clay.GetElementData(clay.ID("search-text")).boundingBox
		point := x - math.round(box.x - search_scroll)
		first, ok := search_text_x(text, 0)
		if !ok {return}
		nearest := math.abs(point - first)
		it := utf8.decode_grapheme_iterator_make(value)
		for part, grapheme in utf8.decode_grapheme_iterate(&it) {
			boundary := grapheme.byte_index + len(part)
			position, found := search_text_x(text, boundary)
			if !found {return}
			if distance := math.abs(point - position); distance < nearest {
				at, nearest = boundary, distance
			}
		}
	}
	search_editor.selection[0] = at
	if !extend {search_editor.selection[1] = at}
	update_text_input()
	dirty = true
}

render_search_text :: proc(renderer: ^sdl.Renderer, rect: sdl.FRect, clip: sdl.Rect) -> bool {
	value := strings.to_string(search_text)
	text, _ := frame_text(fonts[SEARCH_FONT], value == "" ? "Search YouTube" : value)
	if text == nil {return false}
	caret, caret_ok := search_text_x(text, search_editor.selection[0])
	anchor, anchor_ok := search_text_x(text, search_editor.selection[1])
	width, height: c.int
	if !caret_ok || !anchor_ok || !ttf.GetTextSize(text, &width, &height) {return false}
	if value == "" {caret, anchor = 0, 0}
	search_scroll = clamp(search_scroll, 0, max(0, f32(width) + SEARCH_CARET_WIDTH - rect.w))
	if caret < search_scroll {search_scroll = caret}
	if caret + SEARCH_CARET_WIDTH >
	   search_scroll + rect.w {search_scroll = caret + SEARCH_CARET_WIDTH - rect.w}
	visible: sdl.Rect
	if !sdl.GetRectIntersection(clip, pixel_bounds(rect), &visible) {return true}
	if !sdl.SetRenderClipRect(renderer, &visible) {return false}
	saved_clip := clip
	defer _ = sdl.SetRenderClipRect(renderer, &saved_clip)
	x, y := math.round(rect.x - search_scroll), rect.y + (rect.h - f32(height)) / 2
	if edit.has_selection(&search_editor) {
		selection := sdl.FRect{x + min(caret, anchor), rect.y, math.abs(caret - anchor), rect.h}
		if !set_color(renderer, COLOR_TRACK) ||
		   !sdl.RenderFillRect(renderer, &selection) {return false}
	}
	color := value == "" ? COLOR_MUTED : COLOR_TEXT
	if !ttf.SetTextColor(text, u8(color[0]), u8(color[1]), u8(color[2]), u8(color[3])) ||
	   !ttf.DrawRendererText(text, x, math.round(y)) {return false}
	if search_chip_focus >= 0 {return true}
	caret_rect := sdl.FRect {
		max(rect.x, math.round(x + caret - SEARCH_CARET_WIDTH / 2)),
		rect.y + (rect.h - f32(text_sizes[SEARCH_FONT])) / 2,
		SEARCH_CARET_WIDTH,
		f32(text_sizes[SEARCH_FONT]),
	}
	return set_color(renderer, COLOR_TEXT) && sdl.RenderFillRect(renderer, &caret_rect)
}

search_controls_press :: proc(renderer: ^sdl.Renderer, point: clay.Vector2) {
	if !clay.PointerOver(clay.ID("search-wrap")) {
		finish_search_input(sdl.GetRenderWindow(renderer))
		return
	}
	if clay.PointerOver(clay.ID("search")) &&
	   !clay.PointerOver(clay.ID("search-clear")) &&
	   !clay.PointerOver(clay.ID("search-submit")) {
		search_chip_focus = -1
		search_pointer(point[0], sdl.GetModState() & sdl.KMOD_SHIFT != {})
		return
	}
	pointer_press = point
}

search_controls_pointer :: proc(renderer: ^sdl.Renderer, point: clay.Vector2, activate: bool) {
	if !activate {return}
	if pointer_hit(clay.ID("search-clear")) {
		clear_search_input()
		return
	}
	if pointer_hit(clay.ID("search-submit")) {
		submit_search(sdl.GetRenderWindow(renderer), strings.to_string(search_text))
		return
	}
	for i in 0 ..< min(search_visible_chips, len(recent_searches)) {
		if pointer_hit(clay.ID("search-chip", u32(i))) {
			submit_search(sdl.GetRenderWindow(renderer), recent_searches[i])
			return
		}
	}
	if pointer_hit(clay.ID("search")) &&
	   !press_over(clay.ID("search-clear")) &&
	   !press_over(clay.ID("search-submit")) {
		search_chip_focus = -1
		search_pointer(point[0], sdl.GetModState() & sdl.KMOD_SHIFT != {})
	} else if pointer_outside(clay.ID("search-wrap")) {
		finish_search_input(sdl.GetRenderWindow(renderer))
	}
}

search_layout :: proc() {
	modal_scrim()
	portrait := mobile_portrait()
	bar_width := min(scaled(940), safe_width() - scaled(portrait ? 24 : 64))
	border_w := max(u16(1), spacing(2))
	pill_border :=
		search_chip_focus < 0 ? clay.Color{74, 74, 74, 255} : clay.Color{50, 50, 50, 255}
	has_text := strings.builder_len(search_text) > 0
	has_query := strings.trim_space(strings.to_string(search_text)) != ""

	top_anchored := has_screen_keyboard()
	if clay.UI(clay.ID("search-wrap"))(
	{
		layout = {
			sizing = {width = clay.SizingFixed(bar_width)},
			layoutDirection = .TopToBottom,
			childGap = spacing(16),
		},
		floating = {
			attachTo = .Root,
			attachment = {
				element = top_anchored ? .CenterTop : .CenterCenter,
				parent = top_anchored ? .CenterTop : .CenterCenter,
			},
			offset = {
				0,
				top_anchored ? (portrait ? safe_top + scaled(12) : max(scaled(48), safe_top + scaled(16))) : 0,
			},
			zIndex = 11,
		},
	},
	) {
		if clay.UI(clay.ID("search"))(
		{
			layout = {sizing = {width = clay.SizingGrow({})}, padding = clay.PaddingAll(border_w)},
			userData = &POPUP_SHADOW,
			backgroundColor = pill_border,
			cornerRadius = clay.CornerRadiusAll(scaled(45)),
		},
		) {
			if clay.UI(clay.ID("search-input"))(
			{
				layout = {
					sizing = {width = clay.SizingGrow({})},
					padding = portrait ? padding(20, 12, 12, 12) : padding(32, 18, 16, 16),
					childGap = spacing(portrait ? 12 : 18),
					childAlignment = {y = .Center},
				},
				backgroundColor = COLOR_SURFACE,
				cornerRadius = clay.CornerRadiusAll(scaled(43)),
			},
			) {
				icon(.Search, 30)
				if clay.UI(clay.ID("search-text"))(
				{
					layout = {
						sizing = {
							width = clay.SizingGrow({}),
							height = clay.SizingFixed(f32(ttf.GetFontHeight(fonts[SEARCH_FONT]))),
						},
					},
					custom = {customData = &search_editor},
				},
				) {}
				if has_text {
					clear_hovered := pointer_hovered(clay.ID("search-clear"))
					if clay.UI(clay.ID("search-clear"))(
					{
						layout = {
							sizing = {
								width = clay.SizingFixed(scaled(mobile_device ? 64 : 54)),
								height = clay.SizingFixed(scaled(mobile_device ? 64 : 54)),
							},
							childAlignment = {x = .Center, y = .Center},
						},
						backgroundColor = clear_hovered ? COLOR_TRACK : COLOR_HOVER,
						cornerRadius = clay.CornerRadiusAll(scaled(mobile_device ? 32 : 27)),
					},
					) {
						icon(.Close, 24)
					}
				}
				submit_hovered := pointer_hovered(clay.ID("search-submit"))
				submit_bg :=
					has_query ? (submit_hovered ? clay.Color{255, 255, 255, 255} : COLOR_TEXT) : COLOR_HOVER
				if clay.UI(clay.ID("search-submit"))(
				{
					layout = {
						sizing = {height = clay.SizingFixed(scaled(mobile_device ? 64 : 54))},
						padding = portrait ? padding(18, 18, 0, 0) : padding(26, 26, 0, 0),
						childAlignment = {x = .Center, y = .Center},
					},
					backgroundColor = submit_bg,
					cornerRadius = clay.CornerRadiusAll(scaled(mobile_device ? 32 : 27)),
				},
				) {
					label("Search", .Small, has_query ? COLOR_BACKGROUND : COLOR_MUTED)
				}
			}
		}

		// Fit recent search chips onto one clean horizontal row so they stay above any soft keyboard.
		search_visible_chips = 0
		if len(recent_searches) > 0 && fonts[.Small] != nil {
			chip_gap := scaled(14)
			used_w := scaled(16)
			for query in recent_searches {
				tw: c.int
				_ = ttf.GetStringSize(
					fonts[.Small],
					raw_data(query),
					c.size_t(len(query)),
					&tw,
					nil,
				)
				chip_w := f32(tw) + scaled(52)
				next_w := used_w + (search_visible_chips > 0 ? chip_gap : 0) + chip_w
				if search_visible_chips > 0 && next_w > bar_width {break}
				used_w = next_w
				search_visible_chips += 1
			}
			if search_chip_focus >= search_visible_chips {
				search_chip_focus = search_visible_chips - 1
			}
			if search_visible_chips > 0 {
				chip_border := max(u16(1), spacing(2))
				chip_max_w := bar_width - scaled(16) - 2 * f32(chip_border)
				chip_clipped := used_w > bar_width
				if clay.UI(clay.ID("search-chips"))(
				{
					layout = {
						sizing = {width = clay.SizingGrow({})},
						padding = padding(8, 8, 0, 0),
						childGap = spacing(14),
						childAlignment = {y = .Center},
					},
				},
				) {
					for i in 0 ..< search_visible_chips {
						chip_id := clay.ID("search-chip", u32(i))
						active := search_chip_focus == i || pointer_hovered(chip_id)
						if clay.UI(chip_id)(
						{
							layout = {padding = clay.PaddingAll(chip_border)},
							backgroundColor = active ? COLOR_TEXT : clay.Color{58, 58, 58, 255},
							cornerRadius = clay.CornerRadiusAll(scaled(27)),
						},
						) {
							if clay.UI()(
							{
								layout = {
									sizing = {
										width = clay.SizingFit({max = chip_max_w}),
										height = clay.SizingFixed(scaled(50)),
									},
									padding = padding(24, 24, 0, 0),
									childAlignment = {
										x = chip_clipped ? .Left : .Center,
										y = .Center,
									},
								},
								clip = {horizontal = chip_clipped},
								backgroundColor = active ? COLOR_TEXT : COLOR_SURFACE,
								cornerRadius = clay.CornerRadiusAll(scaled(25)),
							},
							) {
								label(
									recent_searches[i],
									.Small,
									active ? COLOR_BACKGROUND : COLOR_TEXT,
								)
							}
						}
					}
				}
			}
		}
	}
}

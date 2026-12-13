package main

import clay "../vendor/clay"
import sdl "vendor:sdl3"

settings_open: bool
settings_selected: int
settings_focus_pending: bool
settings_muted := COLOR_MUTED
settings_disabled := COLOR_TRACK

SETTINGS_FIXED_ROWS :: 2

@(private = "file")
settings_row_count :: proc() -> int {
	return SETTINGS_FIXED_ROWS + len(app_config.sections)
}

open_settings :: proc() {
	account_menu = false
	close_card_menu()
	settings_open = true
	settings_selected = 0
	settings_focus_pending = true
	dirty = true
}

close_settings :: proc() {
	settings_open = false
	buf: [len(Navigation)]Navigation
	items := config_visible_rail(&buf)
	found := false
	for item in items {
		if item == rail_cursor {found = true; break}
	}
	if !found && len(items) > 0 {rail_cursor = items[0]}
	dirty = true
}

settings_key :: proc(code: sdl.Keycode) {
	if code == sdl.K_ESCAPE || code == sdl.K_AC_BACK {
		close_settings()
		return
	}
	count := settings_row_count()
	switch code {
	case sdl.K_UP:
		settings_selected = max(0, settings_selected - 1)
		settings_focus_pending = true
	case sdl.K_DOWN:
		settings_selected = min(count - 1, settings_selected + 1)
		settings_focus_pending = true
	case sdl.K_LEFT, sdl.K_RIGHT:
		delta := code == sdl.K_LEFT ? -1 : 1
		switch settings_selected {
		case 0:
			config_cycle_default_section(delta)
			_ = save_config()
		case 1:
			config_cycle_default_quality(delta)
			_ = save_config()
		case:
			if config_move_section(settings_selected - SETTINGS_FIXED_ROWS, delta) {
				settings_selected += delta
				settings_focus_pending = true
				_ = save_config()
			}
		}
	case sdl.K_RETURN, sdl.K_KP_ENTER:
		switch settings_selected {
		case 0:
			config_cycle_default_section(1)
			_ = save_config()
		case 1:
			config_cycle_default_quality(1)
			_ = save_config()
		case:
			if config_toggle_section(settings_selected - SETTINGS_FIXED_ROWS) {
				_ = save_config()
			} else {
				show_notice("At least one section must stay visible")
			}
		}
	}
	dirty = true
}

settings_pointer :: proc(activate: bool) {
	if activate && pointer_press == nil && !clay.PointerOver(clay.ID("settings-menu")) {
		close_settings()
		return
	}
	if pointer_hit(clay.ID("settings-row", 0)) {
		settings_selected = 0
		if activate {
			config_cycle_default_section(1)
			_ = save_config()
		}
		return
	}
	if pointer_hit(clay.ID("settings-row", 1)) {
		settings_selected = 1
		if activate {
			config_cycle_default_quality(1)
			_ = save_config()
		}
		return
	}
	for _, i in app_config.sections {
		row_index := SETTINGS_FIXED_ROWS + i
		up_id := clay.ID("settings-up", u32(i))
		down_id := clay.ID("settings-down", u32(i))
		if pointer_hit(up_id) {
			settings_selected = row_index
			if activate && config_move_section(i, -1) {
				settings_selected = max(SETTINGS_FIXED_ROWS, row_index - 1)
				_ = save_config()
			}
			return
		}
		if pointer_hit(down_id) {
			settings_selected = row_index
			if activate && config_move_section(i, 1) {
				settings_selected = min(settings_row_count() - 1, row_index + 1)
				_ = save_config()
			}
			return
		}
		if (pointer_hit(clay.ID("settings-toggle", u32(i))) ||
			   pointer_hit(clay.ID("settings-row", u32(row_index)))) &&
		   !press_over(up_id) &&
		   !press_over(down_id) {
			settings_selected = row_index
			if activate {
				if config_toggle_section(i) {
					_ = save_config()
				} else {
					show_notice("At least one section must stay visible")
				}
			}
			return
		}
	}
}

@(private = "file")
settings_option_row :: proc(row_index: u32, title, value, value_id: string) {
	focused := settings_selected == int(row_index)
	if clay.UI(clay.ID("settings-row", row_index))(
	{
		layout = {
			sizing = {width = clay.SizingGrow({}), height = clay.SizingFixed(scaled(64))},
			padding = padding(16, 16, 8, 8),
			childGap = spacing(16),
			childAlignment = {y = .Center},
		},
		backgroundColor = focused ? COLOR_HOVER : COLOR_SURFACE,
		cornerRadius = clay.CornerRadiusAll(scaled(12)),
	},
	) {
		label(title, .Small)
		if clay.UI()({layout = {sizing = {width = clay.SizingGrow({})}}}) {}
		if clay.UI(clay.ID(value_id))(
		{
			layout = {padding = padding(14, 14, 6, 6)},
			backgroundColor = focused ? COLOR_TEXT : COLOR_BACKGROUND,
			cornerRadius = clay.CornerRadiusAll(scaled(8)),
		},
		) {
			label(value, .Small, focused ? COLOR_BACKGROUND : COLOR_TEXT)
		}
	}
}

@(private = "file")
settings_action_button :: proc(id: clay.ElementId, glyph: Icon, enabled: bool) {
	hovered := enabled && pointer_hovered(id)
	if clay.UI(id)(
	{
		layout = {
			sizing = {width = clay.SizingFixed(scaled(44)), height = clay.SizingFixed(scaled(44))},
			childAlignment = {x = .Center, y = .Center},
		},
		backgroundColor = hovered ? COLOR_TRACK : COLOR_BACKGROUND,
		cornerRadius = clay.CornerRadiusAll(scaled(8)),
	},
	) {
		icon(glyph, 22, enabled ? nil : &settings_disabled)
	}
}

settings_layout :: proc() {
	modal_scrim()
	width := min(scaled(760), view_width - scaled(64))
	max_height := view_height - scaled(64)
	if clay.UI(clay.ID("settings-menu"))(
	{
		layout = {
			sizing = {
				width = clay.SizingFixed(width),
				height = clay.SizingFit({max = max_height}),
			},
			layoutDirection = .TopToBottom,
			childGap = spacing(12),
			padding = clay.PaddingAll(spacing(24)),
		},
		userData = &POPUP_SHADOW,
		backgroundColor = COLOR_SURFACE,
		cornerRadius = clay.CornerRadiusAll(scaled(24)),
		floating = {
			attachTo = .Root,
			attachment = {element = .CenterCenter, parent = .CenterCenter},
			zIndex = 11,
		},
	},
	) {
		if clay.UI()(
		{
			layout = {
				layoutDirection = .TopToBottom,
				childGap = spacing(4),
				padding = padding(12, 12, 4, 8),
			},
		},
		) {
			label("Settings", .Heading)
			label("Left and right change or reorder, Enter toggles", .Caption, COLOR_MUTED)
		}
		if clay.UI(clay.ID("settings-scroll"))(
		{
			layout = {
				sizing = {
					width = clay.SizingGrow({}),
					height = clay.SizingFit({max = max(scaled(120), max_height - scaled(136))}),
				},
				layoutDirection = .TopToBottom,
				childGap = spacing(8),
			},
			clip = {vertical = true, childOffset = clay.GetScrollOffset()},
		},
		) {
			settings_option_row(
				0,
				"Default section",
				NAV_ITEMS[config_effective_default_section()].label,
				"settings-default-section-value",
			)
			settings_option_row(
				1,
				"Default quality",
				QUALITY_PREFS[app_config.default_quality].label,
				"settings-default-quality-value",
			)
			if clay.UI()(
			{
				layout = {
					sizing = {width = clay.SizingGrow({}), height = clay.SizingFixed(scaled(1))},
				},
				backgroundColor = COLOR_TRACK,
			},
			) {}
			if clay.UI()({layout = {padding = padding(12, 12, 8, 4)}}) {
				label("Sections", .Caption, COLOR_MUTED)
			}
			for section, i in app_config.sections {
				row_index := SETTINGS_FIXED_ROWS + i
				focused := settings_selected == row_index
				item := NAV_ITEMS[section.id]
				if clay.UI(clay.ID("settings-row", u32(row_index)))(
				{
					layout = {
						sizing = {
							width = clay.SizingGrow({}),
							height = clay.SizingFixed(scaled(60)),
						},
						padding = padding(16, 12, 6, 6),
						childGap = spacing(12),
						childAlignment = {y = .Center},
					},
					backgroundColor = focused ? COLOR_HOVER : COLOR_SURFACE,
					cornerRadius = clay.CornerRadiusAll(scaled(12)),
				},
				) {
					icon(item.icon, 26, section.visible ? nil : &settings_muted)
					if clay.UI()({layout = {sizing = {width = clay.SizingGrow({})}}}) {
						label(item.label, .Small, section.visible ? COLOR_TEXT : COLOR_MUTED)
					}
					settings_action_button(clay.ID("settings-up", u32(i)), .Chevron_Up, i > 0)
					settings_action_button(
						clay.ID("settings-down", u32(i)),
						.Chevron_Down,
						i + 1 < len(app_config.sections),
					)
					toggle_id := clay.ID("settings-toggle", u32(i))
					toggle_hover := pointer_hovered(toggle_id)
					if clay.UI(toggle_id)(
					{
						layout = {
							sizing = {
								width = clay.SizingFixed(scaled(116)),
								height = clay.SizingFixed(scaled(44)),
							},
							padding = padding(12, 12, 0, 0),
							childGap = spacing(8),
							childAlignment = {x = .Center, y = .Center},
						},
						backgroundColor = toggle_hover ? COLOR_TRACK : COLOR_BACKGROUND,
						cornerRadius = clay.CornerRadiusAll(scaled(8)),
					},
					) {
						icon(
							section.visible ? .Show : .Hide,
							20,
							section.visible ? nil : &settings_muted,
						)
						label(
							section.visible ? "Shown" : "Hidden",
							.Caption,
							section.visible ? COLOR_TEXT : COLOR_MUTED,
						)
					}
				}
			}
		}
	}
}

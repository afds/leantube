#+test
package main

import "core:os"
import "core:strings"
import "core:testing"

@(test)
config_saves_reorders_hides_and_reloads_cleanly :: proc(t: ^testing.T) {
	old_config := app_config
	old_dir := config_directory
	dir := "/tmp/leantube-config-test"
	path := "/tmp/leantube-config-test/config.json"
	_ = os.remove(path)
	defer {
		_ = os.remove(path)
		_ = os.remove(dir)
		app_config = old_config
		config_directory = old_dir
	}
	config_directory = dir
	reset_config()

	// Reorder Subscriptions ahead of Search.
	testing.expect(t, !config_move_section(0, -1))
	testing.expect(t, config_move_section(1, -1))
	testing.expect_value(t, app_config.sections[0].id, .Subscriptions)
	testing.expect_value(t, app_config.sections[1].id, .Search)

	// Hide Subscriptions; default section must shift to a visible section.
	testing.expect(t, config_toggle_section(0))
	testing.expect(t, !config_section_visible(.Subscriptions))
	testing.expect(t, config_effective_default_section() != .Subscriptions)

	config_cycle_default_quality(1)
	testing.expect_value(t, app_config.default_quality, .P2160)
	testing.expect_value(t, config_default_max_height(), 2160)
	config_cycle_default_quality(2)
	testing.expect_value(t, app_config.default_quality, .P1080)
	testing.expect_value(t, config_default_max_height(), 1080)

	app_config.default_section = .Channels
	testing.expect(t, save_config())
	saved_bytes, read_err := os.read_entire_file(path, context.allocator)
	testing.expect(t, read_err == nil)
	defer delete(saved_bytes)
	testing.expect(t, strings.contains(string(saved_bytes), CONFIG_SCHEMA_URL))

	reset_config()
	testing.expect(t, load_config())
	testing.expect_value(t, app_config.default_section, .Channels)
	testing.expect_value(t, app_config.default_quality, .P1080)
	testing.expect_value(t, app_config.sections[0].id, .Subscriptions)
	testing.expect(t, !app_config.sections[0].visible)
	testing.expect_value(t, app_config.sections[1].id, .Search)
	testing.expect(t, app_config.sections[1].visible)

	// Cannot hide the last remaining visible section.
	for i in 0 ..< len(app_config.sections) {
		if app_config.sections[i].visible && config_visible_section_count() > 1 {
			testing.expect(t, config_toggle_section(i))
		}
	}
	testing.expect_value(t, config_visible_section_count(), 1)
	for i in 0 ..< len(app_config.sections) {
		if app_config.sections[i].visible {testing.expect(t, !config_toggle_section(i))}
	}
	testing.expect_value(t, config_visible_section_count(), 1)
}

@(test)
config_recovers_from_partial_duplicate_and_all_hidden_files :: proc(t: ^testing.T) {
	old_config := app_config
	old_dir := config_directory
	dir := "/tmp/leantube-config-partial-test"
	path := "/tmp/leantube-config-partial-test/config.json"
	_ = os.make_directory_all(dir)
	defer {
		_ = os.remove(path)
		_ = os.remove(dir)
		app_config = old_config
		config_directory = old_dir
	}
	config_directory = dir

	partial := `{"default_section":"home","default_quality":"720p","sections":[{"id":"unknown","visible":true},{"id":"home","visible":false},{"id":"home","visible":true}]}`
	testing.expect(t, os.write_entire_file(path, transmute([]u8)partial) == nil)
	testing.expect(t, load_config())
	testing.expect_value(t, app_config.default_quality, .P720)
	testing.expect_value(t, app_config.sections[0].id, .Home)
	testing.expect(t, !app_config.sections[0].visible)
	testing.expect(t, config_section_visible(.Channels))
	testing.expect(t, config_effective_default_section() != .Home)

	all_hidden := `{"default_section":"home","default_quality":"best","sections":[{"id":"search","visible":false},{"id":"subscriptions","visible":false},{"id":"channels","visible":false},{"id":"watch_later","visible":false},{"id":"history","visible":false},{"id":"home","visible":false},{"id":"playlists","visible":false},{"id":"liked","visible":false}]}`
	testing.expect(t, os.write_entire_file(path, transmute([]u8)all_hidden) == nil)
	testing.expect(t, load_config())
	testing.expect_value(t, config_visible_section_count(), 1)
	testing.expect(t, app_config.sections[0].visible)
}

@(test)
config_enforces_mobile_feed_section_limit :: proc(t: ^testing.T) {
	old_config, old_mobile := app_config, mobile_device
	defer {app_config = old_config; mobile_device = old_mobile}
	reset_config()
	mobile_device = true
	config_enforce_mobile_limit()

	testing.expect_value(t, config_visible_feed_section_count(), MOBILE_MAX_SECTIONS)
	testing.expect(t, config_section_visible(.Search))
	// Section 0 is Search, 1..5 are visible feed tabs, 6 is Playlists (trimmed).
	testing.expect(t, !config_toggle_section(6))
	// Search toggles independently of the 5 feed tab slots.
	testing.expect(t, config_toggle_section(0) && !config_section_visible(.Search))
	testing.expect(t, config_toggle_section(0) && config_section_visible(.Search))
	// Hiding one visible feed tab frees a slot for Playlists.
	testing.expect(t, config_toggle_section(1))
	testing.expect(t, config_toggle_section(6))
	testing.expect_value(t, config_visible_feed_section_count(), MOBILE_MAX_SECTIONS)
}

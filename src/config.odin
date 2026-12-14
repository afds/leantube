package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

Quality_Preference :: enum {
	Best,
	P2160,
	P1440,
	P1080,
	P720,
	P480,
	P360,
}

QUALITY_PREFS := [Quality_Preference]struct {
	key, label: string,
	max_height: int,
} {
	.Best  = {"best", "Best", 0},
	.P2160 = {"2160p", "2160p", 2160},
	.P1440 = {"1440p", "1440p", 1440},
	.P1080 = {"1080p", "1080p", 1080},
	.P720  = {"720p", "720p", 720},
	.P480  = {"480p", "480p", 480},
	.P360  = {"360p", "360p", 360},
}

CONFIGURABLE_SECTIONS :: [8]Navigation {
	.Search,
	.Subscriptions,
	.Channels,
	.Watch_Later,
	.History,
	.Home,
	.Playlists,
	.Liked,
}

Section_Config :: struct {
	id:      Navigation,
	visible: bool,
}

App_Config :: struct {
	default_section: Navigation,
	default_quality: Quality_Preference,
	sections:        [len(CONFIGURABLE_SECTIONS)]Section_Config,
}

DEFAULT_CONFIG :: App_Config {
	default_section = .Subscriptions,
	default_quality = .Best,
	sections        = {
		{.Search, true},
		{.Subscriptions, true},
		{.Channels, true},
		{.Watch_Later, true},
		{.History, true},
		{.Home, true},
		{.Playlists, true},
		{.Liked, true},
	},
}

app_config: App_Config = DEFAULT_CONFIG
config_directory: string

reset_config :: proc() {
	app_config = DEFAULT_CONFIG
}

quality_from_key :: proc(key: string) -> (Quality_Preference, bool) {
	for pref, q in QUALITY_PREFS {
		if pref.key == key {return q, true}
	}
	return .Best, false
}

config_path :: proc() -> string {
	directory := config_directory
	if directory == "" {directory = auth_directory}
	if directory == "" {directory = app_directory}
	return fmt.aprintf("%s/config.json", directory)
}

CONFIG_SCHEMA_URL :: "https://raw.githubusercontent.com/hyperpuncher/leantube/main/config.schema.json"

@(private = "file")
Config_Section_JSON :: struct {
	id:      string `json:"id"`,
	visible: bool `json:"visible"`,
}

@(private = "file")
Config_JSON :: struct {
	schema:          string `json:"$schema,omitempty"`,
	default_section: string `json:"default_section"`,
	default_quality: string `json:"default_quality"`,
	sections:        []Config_Section_JSON `json:"sections"`,
}

save_config :: proc() -> bool {
	path := config_path()
	defer delete(path)
	sections: [len(CONFIGURABLE_SECTIONS)]Config_Section_JSON
	for section, i in app_config.sections {
		sections[i] = {
			id      = section_key(section.id),
			visible = section.visible,
		}
	}
	payload := Config_JSON {
		schema          = CONFIG_SCHEMA_URL,
		default_section = section_key(app_config.default_section),
		default_quality = QUALITY_PREFS[app_config.default_quality].key,
		sections        = sections[:],
	}
	data, error := json.marshal(payload, {pretty = true, use_spaces = false})
	if error != nil {return false}
	defer delete(data)
	return write_atomic_file(path, data)
}

write_atomic_file :: proc(path: string, data: []u8) -> bool {
	if dir := filepath.dir(path); dir != "" && dir != "." {
		_ = os.make_directory_all(dir)
	}
	temporary := strings.concatenate({path, ".new"})
	defer delete(temporary)
	_ = os.remove(temporary)
	defer os.remove(temporary)
	if os.write_entire_file(temporary, data) != nil {return false}
	return os.rename(temporary, path) == nil
}

load_config :: proc() -> bool {
	reset_config()
	path := config_path()
	defer delete(path)
	data, read_error := os.read_entire_file(path, context.allocator)
	if read_error != nil {return false}
	defer delete(data)
	stored: Config_JSON
	defer {
		delete(stored.schema)
		delete(stored.default_section)
		delete(stored.default_quality)
		for section in stored.sections {delete(section.id)}
		delete(stored.sections)
	}
	if !unmarshal_json(data, &stored) {return false}
	if sec, ok := section_from_key(stored.default_section); ok {
		app_config.default_section = sec
	}
	if q, ok := quality_from_key(stored.default_quality); ok {
		app_config.default_quality = q
	}
	if len(stored.sections) > 0 {
		seen: [Navigation]bool
		count := 0
		for entry in stored.sections {
			id, ok := section_from_key(entry.id)
			if !ok || seen[id] {continue}
			seen[id] = true
			app_config.sections[count] = {
				id      = id,
				visible = entry.visible,
			}
			count += 1
		}
		// Append any newly added sections not yet listed in an older config file.
		for id in CONFIGURABLE_SECTIONS {
			if seen[id] {continue}
			app_config.sections[count] = {
				id      = id,
				visible = true,
			}
			count += 1
		}
		if config_visible_section_count() == 0 {
			app_config.sections[0].visible = true
		}
	}
	config_enforce_mobile_limit()
	return true
}

MOBILE_MAX_SECTIONS :: 5

is_feed_section :: proc(item: Navigation) -> bool {
	return item != .Account && item != .Search && item != .Settings
}

config_visible_section_count :: proc() -> int {
	count := 0
	for section in app_config.sections {
		if section.visible {count += 1}
	}
	return count
}

config_visible_feed_section_count :: proc() -> int {
	count := 0
	for section in app_config.sections {
		if section.visible && is_feed_section(section.id) {count += 1}
	}
	return count
}

config_can_show_section :: proc(index: int) -> bool {
	if index < 0 || index >= len(app_config.sections) {return false}
	section := app_config.sections[index]
	if !mobile_device || section.visible || !is_feed_section(section.id) {return true}
	return config_visible_feed_section_count() < MOBILE_MAX_SECTIONS
}

// On compact phones, keep at most MOBILE_MAX_SECTIONS feed sections visible so Settings
// matches the portrait bottom bar and landscape rail 1-to-1.
config_enforce_mobile_limit :: proc() {
	if !mobile_device {return}
	seen := 0
	for &section in app_config.sections {
		if !section.visible || !is_feed_section(section.id) {continue}
		if seen >= MOBILE_MAX_SECTIONS {
			section.visible = false
		} else {
			seen += 1
		}
	}
	if !config_section_visible(app_config.default_section) {
		app_config.default_section = config_effective_default_section()
	}
}

config_section_visible :: proc(item: Navigation) -> bool {
	if item == .Account || item == .Settings {return true}
	for section in app_config.sections {
		if section.id == item {return section.visible}
	}
	return false
}

config_visible_rail :: proc(out: ^[len(Navigation)]Navigation) -> []Navigation {
	count := 0
	out[count] = .Account
	count += 1
	for section in app_config.sections {
		if !section.visible {continue}
		out[count] = section.id
		count += 1
	}
	out[count] = .Settings
	count += 1
	return out[:count]
}

config_move_section :: proc(index, delta: int) -> bool {
	target := index + delta
	if index < 0 || index >= len(app_config.sections) {return false}
	if target < 0 || target >= len(app_config.sections) {return false}
	app_config.sections[index], app_config.sections[target] =
		app_config.sections[target], app_config.sections[index]
	return true
}

config_toggle_section :: proc(index: int) -> bool {
	if index < 0 || index >= len(app_config.sections) {return false}
	if app_config.sections[index].visible && config_visible_section_count() <= 1 {
		return false
	}
	if !app_config.sections[index].visible && !config_can_show_section(index) {
		return false
	}
	app_config.sections[index].visible = !app_config.sections[index].visible
	if !config_section_visible(app_config.default_section) {
		app_config.default_section = config_effective_default_section()
	}
	return true
}

config_effective_default_section :: proc() -> Navigation {
	if config_section_visible(app_config.default_section) {
		return app_config.default_section
	}
	for section in app_config.sections {
		if section.visible {return section.id}
	}
	return .Home
}

config_cycle_default_section :: proc(delta: int) {
	visible: [len(CONFIGURABLE_SECTIONS)]Navigation
	count := 0
	current := 0
	effective := config_effective_default_section()
	for section in app_config.sections {
		if !section.visible {continue}
		if section.id == effective {current = count}
		visible[count] = section.id
		count += 1
	}
	if count == 0 {return}
	app_config.default_section = visible[(current + delta + count) % count]
}

config_cycle_default_quality :: proc(delta: int) {
	count := len(Quality_Preference)
	app_config.default_quality = Quality_Preference(
		(int(app_config.default_quality) + delta + count) % count,
	)
}

config_default_max_height :: proc() -> int {
	return QUALITY_PREFS[app_config.default_quality].max_height
}

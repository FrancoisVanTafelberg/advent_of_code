package cache_size_checker

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

// Linux: /sys/devices/system/cpu/cpu0/cache/index*/ - one folder per cache.
read_cache_levels :: proc() -> Cache_Levels {
	cache_levels := Cache_Levels{detected = true}
	for cache_index in 0 ..< 16 {
		folder := fmt.tprintf("/sys/devices/system/cpu/cpu0/cache/index%d/", cache_index)
		level_text, level_ok := read_sysfs_value(fmt.tprintf("%slevel", folder))
		if !level_ok do break
		type_text, _ := read_sysfs_value(fmt.tprintf("%stype", folder))
		if type_text != "Data" && type_text != "Unified" do continue
		level, _ := strconv.parse_int(level_text, 10)
		if level < 1 || level > 3 do continue
		size_text, _ := read_sysfs_value(fmt.tprintf("%ssize", folder)) // e.g. "32K"
		size_multiplier := 1
		switch {
		case strings.has_suffix(size_text, "K"): size_multiplier = 1 << 10
		case strings.has_suffix(size_text, "M"): size_multiplier = 1 << 20
		}
		size_number, size_ok := strconv.parse_int(strings.trim_right(size_text, "KM"), 10)
		if !size_ok do hard_error(fmt.tprintf("could not read the size of cache %s (%q) - use --no-cache", folder, size_text))
		cache_levels.level_bytes[level - 1] = max(cache_levels.level_bytes[level - 1], size_number * size_multiplier)
		if level == 1 {
			line_size_text, _ := read_sysfs_value(fmt.tprintf("%scoherency_line_size", folder))
			cache_levels.line_size, _ = strconv.parse_int(line_size_text, 10)
		}
	}
	if cache_levels.level_bytes[0] == 0 || cache_levels.line_size == 0 {
		hard_error("could not read the CPU's caches from /sys/devices/system/cpu/cpu0/cache - use --no-cache")
	}
	return cache_levels
}

@(private = "file")
read_sysfs_value :: proc(path: string) -> (value: string, ok: bool) {
	file_bytes, read_error := os.read_entire_file_from_path(path, context.temp_allocator)
	if read_error != nil do return "", false
	return strings.trim_space(string(file_bytes)), true
}

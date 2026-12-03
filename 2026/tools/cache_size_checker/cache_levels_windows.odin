package cache_size_checker

import "core:fmt"
import win "core:sys/windows"

// Windows: GetLogicalProcessorInformation lists every cache; the data and
// unified ones of levels 1 - 3 are kept (the largest of each level: one
// entry per core or per group of cores, all the same size).
read_cache_levels :: proc() -> Cache_Levels {
	buffer_length: win.DWORD = 0
	win.GetLogicalProcessorInformation(nil, &buffer_length) // (fails, giving the size it needs)
	entry_count := int(buffer_length) / size_of(win.SYSTEM_LOGICAL_PROCESSOR_INFORMATION)
	if entry_count == 0 {
		hard_error(fmt.tprintf("could not read the CPU's caches (GetLogicalProcessorInformation: error %d) - use --no-cache", win.GetLastError()))
	}
	entries := make([]win.SYSTEM_LOGICAL_PROCESSOR_INFORMATION, entry_count)
	if !win.GetLogicalProcessorInformation(raw_data(entries), &buffer_length) {
		hard_error(fmt.tprintf("could not read the CPU's caches (GetLogicalProcessorInformation: error %d) - use --no-cache", win.GetLastError()))
	}

	cache_levels := Cache_Levels{detected = true}
	for entry in entries {
		if entry.Relationship != .RelationCache do continue
		cache := entry.Cache
		if cache.Type != .CacheData && cache.Type != .CacheUnified do continue
		level := int(cache.Level)
		if level < 1 || level > 3 do continue
		cache_levels.level_bytes[level - 1] = max(cache_levels.level_bytes[level - 1], int(cache.Size))
		if level == 1 do cache_levels.line_size = int(cache.LineSize)
	}
	if cache_levels.level_bytes[0] == 0 || cache_levels.line_size == 0 {
		hard_error("Windows listed no level 1 data cache - use --no-cache")
	}
	return cache_levels
}

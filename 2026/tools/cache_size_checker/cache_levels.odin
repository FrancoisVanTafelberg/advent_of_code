package cache_size_checker

// The CPU's data caches: read from the OS (cache_levels_windows.odin,
// cache_levels_linux.odin). L1 and L2 are each core's own; L3 is shared.
Cache_Levels :: struct {
	detected:    bool,
	line_size:   int,    // bytes
	level_bytes: [3]int, // L1 data, L2, L3 - bytes (0: the CPU has no such level)
}

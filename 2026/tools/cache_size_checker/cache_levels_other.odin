#+build !windows
#+build !linux
package cache_size_checker

// Other systems: reading the caches isn't written for them yet.
read_cache_levels :: proc() -> Cache_Levels {
	hard_error("reading the CPU's caches is only written for Windows and Linux - use --no-cache")
}

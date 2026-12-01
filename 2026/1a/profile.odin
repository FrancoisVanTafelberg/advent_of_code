package main

/*
    A tiny profiler. Built in by run_dev.cmd (-define:PROFILE=true, the default);
    run.cmd / build.cmd build with -define:PROFILE=false and every call below
    compiles to nothing.

    EVERY PROC starts with one line:

        my_proc :: proc(...) {
            profiler_scope()           // named after the proc (#caller_location)
            ...
        }

    The scope ends when the proc returns (Odin's @(deferred_out)), however it
    returns. To time a part of a proc, or a call you don't own, name it and
    put it in a block:

        {
            profiler_scope("parse grid")
            grid = parse(lines)
        }

    profiler_report() prints, sorted by total time: calls, total, average, worst
    and share of the run. Times are inclusive (a proc's time includes what it
    calls), so a recursive proc counts its nested calls twice in "total".
    Single-threaded: don't call profiler_scope from other threads.
*/

import "core:fmt"
import "core:slice"
import "core:time"

PROFILE :: #config(PROFILE, true)

Profiler_Entry :: struct {
	name:           string,
	call_count:     i64,
	total_duration: time.Duration,
	worst_duration: time.Duration,
}

when PROFILE {
	@(private = "file") profiler_entries: 	map[string]Profiler_Entry
	@(private = "file") profiler_start: 	time.Tick
	@(private = "file") profiler_started: 	bool
}

@(deferred_out = profiler_scope_end)
profiler_scope :: #force_inline proc(name := "", caller_location := #caller_location) -> (string, time.Tick) {
	when PROFILE {
		if !profiler_started {
			profiler_started = true
			profiler_start = time.tick_now()
		}
		return name if name != "" else caller_location.procedure, time.tick_now()
	} else {
		return "", {}
	}
}

profiler_scope_end :: #force_inline proc(name: string, scope_start: time.Tick) {
	when PROFILE {
		scope_duration := time.tick_since(scope_start)
		if name not_in profiler_entries do profiler_entries[name] = Profiler_Entry{name = name}
		entry := &profiler_entries[name]
		entry.call_count += 1
		entry.total_duration += scope_duration
		if scope_duration > entry.worst_duration do entry.worst_duration = scope_duration
	}
}

profiler_report :: proc() {
	when PROFILE {
		wall_duration := time.tick_since(profiler_start)
		rows := make([]Profiler_Entry, len(profiler_entries), context.temp_allocator)
		index := 0
		for _, entry in profiler_entries {
			rows[index] = entry
			index += 1
		}
		slice.sort_by(rows, proc(first_entry, second_entry: Profiler_Entry) -> bool {
			return first_entry.total_duration > second_entry.total_duration
		})

		fmt.println()
		fmt.printfln("--- profile (%.3f ms wall) ---", to_milliseconds(wall_duration))
		fmt.printfln("%-32s %10s %12s %12s %12s %7s", "scope", "calls", "total ms", "average us", "worst us", "%")
		for row in rows {
			share_percent := wall_duration > 0 ? 100 * f64(row.total_duration) / f64(wall_duration) : 0
			average_microseconds := to_microseconds(row.total_duration) / f64(row.call_count)
			fmt.printfln("%-32s %10d %12.3f %12.3f %12.3f %6.1f%%",
				row.name, row.call_count, to_milliseconds(row.total_duration), average_microseconds,
				to_microseconds(row.worst_duration), share_percent)
		}
	}
}

@(private = "file")
to_milliseconds :: proc(duration: time.Duration) -> f64 { return time.duration_milliseconds(duration) }
@(private = "file")
to_microseconds :: proc(duration: time.Duration) -> f64 { return time.duration_microseconds(duration) }

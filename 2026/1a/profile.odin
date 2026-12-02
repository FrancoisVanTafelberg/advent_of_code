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

    THREADS: each thread records into its own table (made at its first scope,
    on its own cache lines), so worker tasks are profiled with no locks.
    profiler_report() merges the tables - call it after thread_pool_shutdown(), once
    the workers have stopped.

    profiler_report() prints, sorted by total time: calls, total, average,
    worst, the share of the run's wall time, and how many threads ran it.
    Times are inclusive (a proc's time includes what it calls), so a recursive
    proc counts its nested calls twice in "total". With workers, "total" adds
    up every thread's time, so a share can pass 100%.

    THE PROFILER'S OWN COST: every scope costs two clock reads and a table
    update. profiler_begin() times a few thousand empty scopes to find what
    one costs; the report ends with scopes run x that cost = the profiler's
    total time. Compare a row with its calls x the cost per scope: if they
    are close, the row is mostly the profiler (each row's total also includes
    the cost of the scopes nested inside it).

    (Procs marked "contextless", and the profiler's own, have no scope.)
*/

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:sync"
import "core:time"

PROFILE :: #config(PROFILE, true)

PROFILER_CALIBRATION_BATCHES          :: 5    // the fastest batch is kept (the least disturbed)
PROFILER_CALIBRATION_SCOPES_PER_BATCH :: 4000
PROFILER_CALIBRATION_NAME             :: "profiler calibration"

Profiler_Entry :: struct {
	name:           string,
	call_count:     i64,
	total_duration: time.Duration,
	worst_duration: time.Duration,
	thread_count:   int, // (in the merged report: how many threads ran it)
}

// One thread's entries. Each thread writes only its own: on its own cache lines.
Profiler_Thread_Table :: struct #align(CACHE_LINE) {
	entries: map[string]Profiler_Entry,
}

when PROFILE {
	@(private = "file") profiler_start: 	time.Tick
	@(private = "file") profiler_nanoseconds_per_scope: 	f64 // (profiler_calibrate)
	@(private = "file") profiler_tables_lock: 	sync.Mutex
	@(private = "file") profiler_tables: 	[dynamic]^Profiler_Thread_Table
	@(private = "file", thread_local) profiler_this_thread_table: ^Profiler_Thread_Table
}

// The start of the run's wall time (the first thing main does), after
// measuring what one scope costs.
profiler_begin :: proc() {
	when PROFILE {
		profiler_calibrate()
		profiler_start = time.tick_now()
	}
}

// What one empty scope costs: the fastest of a few batches of them, divided
// by the batch's size. Its entry is removed again, so it isn't in the table.
@(private = "file")
profiler_calibrate :: proc() {
	when PROFILE {
		fastest_batch_duration := max(time.Duration)
		for _ in 0 ..< PROFILER_CALIBRATION_BATCHES {
			batch_start := time.tick_now()
			for _ in 0 ..< PROFILER_CALIBRATION_SCOPES_PER_BATCH {
				profiler_scope(PROFILER_CALIBRATION_NAME) // (ends at the end of each pass of the loop)
			}
			fastest_batch_duration = min(fastest_batch_duration, time.tick_since(batch_start))
		}
		profiler_nanoseconds_per_scope = f64(fastest_batch_duration) / f64(PROFILER_CALIBRATION_SCOPES_PER_BATCH)
		delete_key(&profiler_this_thread_table.entries, PROFILER_CALIBRATION_NAME)
	}
}

@(deferred_out = profiler_scope_end)
profiler_scope :: #force_inline proc(name := "", caller_location := #caller_location) -> (string, time.Tick) {
	when PROFILE {
		return name if name != "" else caller_location.procedure, time.tick_now()
	} else {
		return "", {}
	}
}

profiler_scope_end :: #force_inline proc(name: string, scope_start: time.Tick) {
	when PROFILE {
		scope_duration := time.tick_since(scope_start)
		table := profiler_this_thread_table
		if table == nil do table = profiler_register_this_thread()
		if name not_in table.entries do table.entries[name] = Profiler_Entry{name = name}
		entry := &table.entries[name]
		entry.call_count += 1
		entry.total_duration += scope_duration
		if scope_duration > entry.worst_duration do entry.worst_duration = scope_duration
	}
}

// This thread's table, made and listed at its first scope. (The heap
// allocator, not the context's: the table outlives any task's allocator.)
@(private = "file")
profiler_register_this_thread :: proc() -> ^Profiler_Thread_Table {
	when PROFILE {
		heap := runtime.heap_allocator()
		table := new(Profiler_Thread_Table, heap)
		table.entries = make(map[string]Profiler_Entry, 64, heap)
		sync.mutex_lock(&profiler_tables_lock)
		if profiler_tables.allocator.procedure == nil do profiler_tables.allocator = heap
		append(&profiler_tables, table)
		sync.mutex_unlock(&profiler_tables_lock)
		profiler_this_thread_table = table
		return table
	} else {
		return nil
	}
}

profiler_report :: proc() {
	when PROFILE {
		wall_duration := time.tick_since(profiler_start)

		// Every thread's entries merged by name.
		merged_entries := make(map[string]Profiler_Entry, 64, context.temp_allocator)
		sync.mutex_lock(&profiler_tables_lock)
		for table in profiler_tables {
			for name, thread_entry in table.entries {
				if name not_in merged_entries do merged_entries[name] = Profiler_Entry{name = name}
				merged_entry := &merged_entries[name]
				merged_entry.call_count += thread_entry.call_count
				merged_entry.total_duration += thread_entry.total_duration
				merged_entry.worst_duration = max(merged_entry.worst_duration, thread_entry.worst_duration)
				merged_entry.thread_count += 1
			}
		}
		sync.mutex_unlock(&profiler_tables_lock)

		rows := make([]Profiler_Entry, len(merged_entries), context.temp_allocator)
		index := 0
		for _, entry in merged_entries {
			rows[index] = entry
			index += 1
		}
		slice.sort_by(rows, proc(first_entry, second_entry: Profiler_Entry) -> bool {
			return first_entry.total_duration > second_entry.total_duration
		})

		fmt.println()
		fmt.printfln("--- profile (%.3f ms wall) ---", to_milliseconds(wall_duration))
		fmt.printfln("%-32s %10s %12s %12s %12s %7s %8s", "scope", "calls", "total ms", "average us", "worst us", "%", "threads")
		for row in rows {
			share_percent := wall_duration > 0 ? 100 * f64(row.total_duration) / f64(wall_duration) : 0
			average_microseconds := to_microseconds(row.total_duration) / f64(row.call_count)
			fmt.printfln("%-32s %10d %12.3f %12.3f %12.3f %6.1f%% %8d",
				row.name, row.call_count, to_milliseconds(row.total_duration), average_microseconds,
				to_microseconds(row.worst_duration), share_percent, row.thread_count)
		}

		// The profiler's own time: every scope run x what one costs.
		total_scope_count: i64 = 0
		for row in rows do total_scope_count += row.call_count
		profiler_milliseconds := f64(total_scope_count) * profiler_nanoseconds_per_scope / 1e6
		profiler_share_percent := wall_duration > 0 ? 100 * profiler_milliseconds / to_milliseconds(wall_duration) : 0
		fmt.println()
		fmt.printfln("profiler overhead: %d scopes x ~%.0f ns each = ~%.3f ms (%.1f%% of wall; summed over threads)",
			total_scope_count, profiler_nanoseconds_per_scope, profiler_milliseconds, profiler_share_percent)
		fmt.println("  (a row whose total is close to calls x the cost per scope is mostly the profiler)")
	}
}

@(private = "file")
to_milliseconds :: proc(duration: time.Duration) -> f64 { return time.duration_milliseconds(duration) }
@(private = "file")
to_microseconds :: proc(duration: time.Duration) -> f64 { return time.duration_microseconds(duration) }

package main

// Advent of Code 2026 - day 1, part a.
//
//   run.cmd [input]       optimised build, then run   (default input: input.txt)
//   run_dev.cmd [input]   unoptimised + debug + profiler, then run
//   build.cmd             optimised build only
//
// Profiling: every proc starts with `profiler_scope()` (see profile.odin). In
// run_dev builds a table of calls / total / avg / worst per proc is printed
// at exit; in run / build builds it compiles to nothing.
//
// Threads: thread_pool.odin (job_parallel_for). Memory: fixed_memory_pool.odin
// (one fixed pool of parsed lines, allocated up front). Cache lines: cacheline.odin.
// Workers: 0 by default (everything on the main thread). AOC_WORKERS=<number>
// or AOC_WORKERS=auto (physical cores - 1) once a puzzle's work is split up.

import "core:fmt"
import "core:os"

// --- The puzzle: change these for each day ---------------------------------

// The most input lines this puzzle may have. The pool is allocated once up
// front: MAX_INPUT_LINES * size_of(Line_Record) of address space; the OS only
// gives RAM for the slots actually written. Past it: a hard error.
MAX_INPUT_LINES :: 1 << 20

// One input line, parsed. Every line of an AoC input has the same structure,
// so one record type fits all of them. (This day's placeholder: the line's
// length and the sum of its digits.)
Line_Record :: struct {
	text:            string,
	character_count: int,
	digit_sum:       int,
}

// Lines a parse / solve task takes at once. Big enough that a task is worth
// handing to a thread; small enough to keep every worker busy.
PARSE_CHUNK_LINES   :: 4096
SOLVE_CHUNK_RECORDS :: 4096

line_record_pool: Fixed_Memory_Pool(Line_Record, MAX_INPUT_LINES)

// ----------------------------------------------------------------------------

main :: proc() {
	profiler_begin()
	thread_pool_init()

	path := len(os.args) > 1 ? os.args[1] : "input.txt" // Accepts a filename/path as input, otherwise defaults to input.txt in the same folder.
	run(path)

	thread_pool_shutdown()  // (the workers stopped first: their profiler tables are complete)
	thread_pool_report()
	profiler_report()
}

run :: proc(path: string) {
	profiler_scope() // Add this to the top of every proc to add profiling. Uses the proc name by default.

	fmt.println("Say Hi to your Mom")
	fmt.printfln("%d worker threads", thread_pool_worker_count())

	fixed_memory_pool_init(&line_record_pool, "line records (MAX_INPUT_LINES)")

	lines, read_ok := read_lines(path)
	if !read_ok do hard_error("File read failed. Bad!") // (read_text has printed why just above)
	if len(lines) == 0 do hard_error(fmt.tprintf("%s has no lines - the wrong file?", path))

	fmt.printfln("%s: %d lines", path, len(lines))
	for line, line_index in lines {
		if line_index >= 5 {
			fmt.printfln("  ... (%d more)", len(lines) - 5)
			break
		}
		fmt.printfln("  %d: %s", line_index + 1, line)
	}

	records := parse_lines(lines)
	fmt.printfln("answer: %d", solve(records))
}

// --- Parsing: every line into its record, in parallel ----------------------

Parse_Job_Data :: struct {
	lines:   []string,      // read only while the tasks run
	records: []Line_Record, // each task writes only its own range of these
}

parse_lines :: proc(lines: []string) -> []Line_Record {
	profiler_scope()

	// Take the slots on this thread, then fill them in parallel by index:
	// records[i] is always lines[i], whatever the worker count.
	records := fixed_memory_pool_take_many(&line_record_pool, len(lines))
	parse_job_data := Parse_Job_Data{lines = lines, records = records}
	job_parallel_for(len(lines), PARSE_CHUNK_LINES, parse_line_range, &parse_job_data)
	return records
}

// One task: lines first_index ..< end_index.
parse_line_range :: proc(data: rawptr, first_index, end_index: int) {
	profiler_scope()

	parse_job_data := (^Parse_Job_Data)(data)
	for line_index in first_index ..< end_index {
		parse_job_data.records[line_index] = parse_line(parse_job_data.lines[line_index])
	}
}

parse_line :: proc(line: string) -> Line_Record {
	profiler_scope()

	record := Line_Record{text = line, character_count = len(line)}
	// Byte by byte, not `for character in line`: that decodes UTF-8 into runes,
	// which AoC's plain ASCII input doesn't need - about 40% slower on a
	// 300,000-line input. (Use the rune loop only for text that may hold
	// non-ASCII characters.)
	for byte_index in 0 ..< len(line) {
		character := line[byte_index]
		if character >= '0' && character <= '9' do record.digit_sum += int(character - '0')
	}
	return record
}

// --- Solving: each chunk's part in parallel, added up in order --------------

// One chunk's result. The tasks write theirs side by side in one array, so
// each is on its own cache line (cacheline.odin: no false sharing).
Chunk_Sum :: struct #align(CACHE_LINE) {
	value: int,
}
// Why: solve_record_range adds to its chunk's sum once per record, and
// neighbouring chunks run on different workers at the same time. Without the
// #align, 8 Chunk_Sums (8 bytes each) would share one 64-byte line and those
// workers would fight over it on every record. Removing the #align would still
// give the right answer - just slower with more workers - so this makes it a
// build error instead (what the two checks mean: cacheline.odin).
#assert(align_of(Chunk_Sum) >= CACHE_LINE && size_of(Chunk_Sum) % CACHE_LINE == 0)

Solve_Job_Data :: struct {
	records:    []Line_Record, // read only while the tasks run
	chunk_sums: []Chunk_Sum,   // one per chunk: each task writes only its own
}

solve :: proc(records: []Line_Record) -> int {
	profiler_scope()

	chunk_count := (len(records) + SOLVE_CHUNK_RECORDS - 1) / SOLVE_CHUNK_RECORDS
	solve_job_data := Solve_Job_Data {
		records    = records,
		chunk_sums = make([]Chunk_Sum, chunk_count, context.temp_allocator),
	}
	job_parallel_for(len(records), SOLVE_CHUNK_RECORDS, solve_record_range, &solve_job_data)

	// Added up here, in chunk order: the same answer for any worker count.
	total := 0
	for chunk_sum in solve_job_data.chunk_sums do total += chunk_sum.value
	return total
}

// One task: records first_index ..< end_index, into its chunk's sum.
solve_record_range :: proc(data: rawptr, first_index, end_index: int) {
	profiler_scope()

	solve_job_data := (^Solve_Job_Data)(data)
	chunk_sum := &solve_job_data.chunk_sums[first_index / SOLVE_CHUNK_RECORDS]
	for record in solve_job_data.records[first_index:end_index] {
		// Wrapping just a part of a proc with profiling.
		// Give the scope its own name and put it in a block.
		// This profiling scope ends with the block itself.
		{
			profiler_scope("solve: per record")
			chunk_sum.value += record.character_count + record.digit_sum
		}
	}
}

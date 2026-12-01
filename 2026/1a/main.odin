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

import "core:fmt"
import "core:os"

main :: proc() {
	path := len(os.args) > 1 ? os.args[1] : "input.txt"
	run(path)
	profiler_report() // after run() has returned, so its own time is in the table
}

run :: proc(path: string) {
	profiler_scope() // <- the one line every proc gets: times this proc, named after it

	fmt.println("Hello World")

	lines, read_ok := read_lines(path)
	if !read_ok do return

	fmt.printfln("%s: %d lines", path, len(lines))
	for line, line_index in lines {
		if line_index >= 5 {
			fmt.printfln("  ... (%d more)", len(lines) - 5)
			break
		}
		fmt.printfln("  %d: %s", line_index + 1, line)
	}

	fmt.printfln("answer: %d", solve(lines))
}

solve :: proc(lines: []string) -> int {
	profiler_scope()

	total := 0
	for line in lines {
		// Wrapping just a part of a proc: give the scope its own name and
		// put it in a block - it ends with the block.
		{
			profiler_scope("solve: per line")
			total += len(line)
		}
	}
	return total
}

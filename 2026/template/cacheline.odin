package main

/*
    CACHE LINES: KEEPING FALSE SHARING OUT.

    A CPU core moves memory in 64-byte CACHE LINES for non-unusual CPUs.
    False sharing: two threads writing DIFFERENT data that happens to sit on the 
    SAME line - every write pulls the whole line away from the other core, 
    so they run as if they shared the data.

    THE RULE: data that different threads WRITE, side by side - one per
    worker, one per task or chunk, or a counter every thread bumps - is its own
    type with #align(CACHE_LINE). size_of then rounds up to whole lines, so in
    an array (or next to other fields) no two of them share a line. Odin's
    heap allocator honours align_of, so make / new keep it.

    Data that threads only READ can share lines freely.

    THE CHECKS: every such type gets a #assert below (or next to the type, for
    a puzzle's own types): a build fails if one loses its alignment.
*/

CACHE_LINE :: 64 // x86-64 (AMD and Intel). Apple's M-series uses 128.

// An int alone on its own cache line: a counter every thread bumps.
Cache_Line_Int :: struct #align(CACHE_LINE) {
	value: int,
}

// Are two addresses on the same cache line? (For checking a layout by hand.)
cache_same_line :: proc(first_address, second_address: rawptr) -> bool {
	profiler_scope()
	return uintptr(first_address) / CACHE_LINE == uintptr(second_address) / CACHE_LINE
}

// The template's own types that different threads write side by side.
//
// What each check means: align_of >= CACHE_LINE makes every value START on a
// new cache line; size_of a whole number of lines makes the NEXT value (the
// next element of an array, the next field) start on a new line too. Both
// together: no two values share a line, so two threads writing two of them
// never slow each other down (false sharing - see the top of this file).
// Why a check at all: losing the #align on a type (an edit, a copy-paste
// into a new type) still compiles and still gives the right answers - it only
// gets slower with more workers, which is easy to miss. The check makes it a
// build error instead.

// Fixed_Memory_Pool's used_count is one of these: every thread taking a slot
// adds to it at once (an atomic add), so it must not share a line with
// anything else.
#assert(align_of(Cache_Line_Int) >= CACHE_LINE && size_of(Cache_Line_Int) % CACHE_LINE == 0)

// Every task's end subtracts 1 from its group's pending_count, from whichever
// thread ran it, while the waiting thread keeps reading it. A group often
// sits on the stack next to the caller's own variables (job_parallel_for's
// `group`): without its own line, those writes would slow the caller down.
#assert(align_of(Job_Group) >= CACHE_LINE && size_of(Job_Group) % CACHE_LINE == 0)

// thread_pool.worker_stats is an array with one entry per thread, and each
// thread updates its own entry after every task. Side by side without
// alignment, neighbouring workers would be writing the same line constantly.
#assert(align_of(Worker_Stats) >= CACHE_LINE && size_of(Worker_Stats) % CACHE_LINE == 0)

// Each thread's table is written by that thread alone (its map changes as
// new scope names are first seen), and the tables are allocated one after
// another on the heap, so two threads' tables could otherwise share a line.
// (The per-scope updates go to each map's own heap block, not to this struct.)
#assert(align_of(Profiler_Thread_Table) >= CACHE_LINE && size_of(Profiler_Thread_Table) % CACHE_LINE == 0)

// A pool's used_count is written by every thread taking a slot, while its
// other fields (name, items) are only read - on every slot access, by every
// thread. If used_count shared their line, each take would make every
// thread's next read of `items` wait. This checks that used_count really
// starts on a line of its own inside the struct: it fails if used_count is
// ever changed to a plain int instead of a Cache_Line_Int.
// (Any T and CAPACITY give the same layout, so Fixed_Memory_Pool(int, 1) stands in.)
#assert(offset_of(Fixed_Memory_Pool(int, 1), used_count) % CACHE_LINE == 0)

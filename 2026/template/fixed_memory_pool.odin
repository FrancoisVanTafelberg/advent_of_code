package main

/*
    THE FIXED MEMORY POOL.

    Fixed_Memory_Pool(T, CAPACITY): CAPACITY slots of T, allocated ONCE up
    front in one block straight from the OS (core:mem/virtual). The OS hands
    out zeroed pages only when they are first written, so a generous
    capacity costs address space, not RAM.

      * fixed_memory_pool_init:      allocate the block (once, at the start).
      * fixed_memory_pool_take:      the next slot, zeroed - from any thread
                                     (an atomic counter).
      * fixed_memory_pool_take_many: the next `count` slots as one slice -
                                     take them on one thread, then fill them
                                     in parallel by index (job_parallel_for):
                                     the same result for any number of workers.
      * fixed_memory_pool_items:     every slot taken so far, in order.
      * fixed_memory_pool_reset:     empty it again (the used slots zeroed).
      * fixed_memory_pool_release:   give the block back to the OS.

    Slots never move and are never freed one at a time: an AoC input is read
    once, line by line, so the pool only grows.

    FULL IS A HARD ERROR, never a silent clamp: the message names the pool
    and the limit to raise, then the program stops.
*/

import "core:fmt"
import "core:mem/virtual"
import "core:sync"

Fixed_Memory_Pool :: struct($T: typeid, $CAPACITY: int) {
	// Read-only after fixed_memory_pool_init: threads only read these, so they can share a line.
	name:           string,
	items:          [^]T,
	reserved_bytes: uint,
	// Written by every thread that takes a slot: on its own cache line (cacheline.odin).
	used_count:     Cache_Line_Int,
}

fixed_memory_pool_init :: proc(pool: ^Fixed_Memory_Pool($T, $CAPACITY), name: string) {
	profiler_scope()

	if pool.items != nil do return
	byte_count := uint(CAPACITY * size_of(T))
	memory, allocation_error := virtual.reserve_and_commit(byte_count)
	if allocation_error != nil {
		hard_error(fmt.tprintf("the %s pool: could not allocate %d MB (%v)", name, byte_count >> 20, allocation_error))
	}
	pool.name = name
	pool.items = ([^]T)(raw_data(memory))
	pool.reserved_bytes = byte_count
	pool.used_count.value = 0
}

// The next free slot, zeroed. Safe from any thread.
fixed_memory_pool_take :: proc(pool: ^Fixed_Memory_Pool($T, $CAPACITY)) -> ^T {
	profiler_scope()

	slot_index := sync.atomic_add(&pool.used_count.value, 1) // (returns the count before the add)
	if slot_index >= CAPACITY {
		fixed_memory_pool_full(pool.name, CAPACITY, size_of(T))
	}
	return &pool.items[slot_index]
}

// The next `count` slots as one slice, zeroed. Safe from any thread.
fixed_memory_pool_take_many :: proc(pool: ^Fixed_Memory_Pool($T, $CAPACITY), count: int) -> []T {
	profiler_scope()

	first_index := sync.atomic_add(&pool.used_count.value, count)
	if first_index + count > CAPACITY {
		fixed_memory_pool_full(pool.name, CAPACITY, size_of(T))
	}
	return pool.items[first_index:first_index + count]
}

// Every slot taken so far. (Read it once the threads filling it are done.)
fixed_memory_pool_items :: proc(pool: ^Fixed_Memory_Pool($T, $CAPACITY)) -> []T {
	profiler_scope()

	used_count := min(sync.atomic_load(&pool.used_count.value), CAPACITY)
	return pool.items[:used_count]
}

// Empty the pool for reuse: the used slots zeroed again.
fixed_memory_pool_reset :: proc(pool: ^Fixed_Memory_Pool($T, $CAPACITY)) {
	profiler_scope()

	for &used_slot in fixed_memory_pool_items(pool) do used_slot = {}
	pool.used_count.value = 0
}

fixed_memory_pool_release :: proc(pool: ^Fixed_Memory_Pool($T, $CAPACITY)) {
	profiler_scope()

	if pool.items == nil do return
	virtual.release(pool.items, pool.reserved_bytes)
	pool.items = nil
	pool.reserved_bytes = 0
	pool.used_count.value = 0
}

// (No profiler scope: it never returns.)
@(private = "file")
fixed_memory_pool_full :: proc(name: string, capacity, slot_size: int) -> ! {
	hard_error(fmt.tprintf(
		"the %s pool is full: all %d slots (%d bytes each) are used. Raise its capacity - a fixed limit, never a clamp",
		name, capacity, slot_size))
}

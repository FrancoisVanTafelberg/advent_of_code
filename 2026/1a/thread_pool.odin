package main

/*
    THE THREAD POOL.

    One queue of small tasks, run by WORKER threads started once at the start.

        job_submit(procedure, data, &group)      // queue one task
        job_group_wait(&group)                   // wait for a group of tasks
        job_parallel_for(item_count, chunk_size, procedure, data)
                                                 // split 0 ..< item_count into
                                                 // chunks, one task each, and wait

      * WORKERS: 0 BY DEFAULT - every task runs at once on the thread that
        submits it, the same work in the same order. Splitting a puzzle into
        parallel work needs planning per puzzle, so threads are opt-in:
        AOC_WORKERS=<number> (0 - MAX_WORKERS), or AOC_WORKERS=auto for
        physical cores - 1 (the main thread is the last core), capped at
        MAX_WORKERS. Any other value is a hard error (hard_error.odin).
      * THE WAITING THREAD HELPS: job_group_wait runs queued tasks itself
        while it waits, so it never just sleeps (and a task can submit and
        wait for tasks of its own without a deadlock).
      * Each worker has its own context.temp_allocator, cleared after every
        task: nothing allocated there may outlive the task.

    RULES for every task (they keep it race-free and the answer the same for
    0, 1 or 16 workers):
      1. read data nobody changes while the tasks run; write only your own
         output (your slots, your chunk's result);
      2. combine the results on the waiting thread afterwards, in index order;
      3. per-task or per-worker results that sit side by side are
         #align(CACHE_LINE) (cacheline.odin).
*/

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:sync"
import system_info "core:sys/info"
import "core:thread"
import "core:time"

MAX_WORKERS        :: 32
JOB_QUEUE_CAPACITY :: 4096 // tasks queued at once; past it a task runs at once on the submitting thread

Job_Procedure       :: #type proc(data: rawptr)
Job_Range_Procedure :: #type proc(data: rawptr, first_index, end_index: int)

// A set of tasks to wait for together. Every finishing task writes it, from
// any thread: on its own cache line.
Job_Group :: struct #align(CACHE_LINE) {
	pending_count: i32, // (atomic) tasks submitted and not yet finished
}

Job :: struct {
	procedure: Job_Procedure,
	data:      rawptr,
	group:     ^Job_Group,
}

// One thread's counts. Each thread writes only its own, side by side in an
// array: each on its own cache line.
Worker_Stats :: struct #align(CACHE_LINE) {
	tasks_run:     i64,
	busy_duration: time.Duration,
}

Thread_Pool :: struct {
	lock:         sync.Mutex,
	wake_signal:  sync.Cond,
	queue:        [JOB_QUEUE_CAPACITY]Job,
	queue_head:   int,
	queue_count:  int,
	quitting:     bool,
	worker_count: int,
	workers:      [MAX_WORKERS]^thread.Thread,
	// [0] the main thread (when it helps while waiting), [1 ..] the workers.
	worker_stats: [MAX_WORKERS + 1]Worker_Stats,
}

@(private = "file") thread_pool: Thread_Pool
// This thread's slot in worker_stats: 0 on the main thread, set by each worker.
@(private = "file", thread_local) job_stats_slot: int

// Start the workers (once, at the start of main).
thread_pool_init :: proc() {
	profiler_scope()

	wanted_worker_count := thread_pool_wanted_worker_count()
	for worker_index in 0 ..< wanted_worker_count {
		worker_thread := thread.create(job_worker_main)
		if worker_thread == nil {
			hard_error(fmt.tprintf("could not create worker thread %d of %d", worker_index + 1, wanted_worker_count))
		}
		worker_thread.user_index = worker_index
		thread_pool.workers[worker_index] = worker_thread
		thread_pool.worker_count += 1
		thread.start(worker_thread)
	}
}

// Every queued task run, then the workers stopped (once, at the end of main).
thread_pool_shutdown :: proc() {
	profiler_scope()

	sync.mutex_lock(&thread_pool.lock)
	thread_pool.quitting = true
	sync.cond_broadcast(&thread_pool.wake_signal)
	sync.mutex_unlock(&thread_pool.lock)
	for worker_thread in thread_pool.workers[:thread_pool.worker_count] {
		thread.join(worker_thread)
		thread.destroy(worker_thread)
	}
}

thread_pool_worker_count :: proc() -> int {
	profiler_scope()

	return thread_pool.worker_count
}

// 0 by default; AOC_WORKERS=<number> (0 - MAX_WORKERS), or AOC_WORKERS=auto:
// physical cores - 1, capped at MAX_WORKERS. Anything else: a hard error.
thread_pool_wanted_worker_count :: proc() -> int {
	profiler_scope()

	environment_value := os.get_env("AOC_WORKERS", context.temp_allocator)
	if environment_value == "" do return 0

	if environment_value == "auto" {
		physical_core_count, _, core_count_ok := system_info.cpu_core_count()
		if !core_count_ok || physical_core_count <= 0 {
			hard_error("AOC_WORKERS=auto: could not read the CPU's physical core count - set AOC_WORKERS=<number> instead")
		}
		return min(physical_core_count - 1, MAX_WORKERS)
	}

	requested_count, parse_ok := strconv.parse_int(environment_value)
	if !parse_ok {
		hard_error(fmt.tprintf("AOC_WORKERS=%q is not a number or \"auto\"", environment_value))
	}
	if requested_count < 0 || requested_count > MAX_WORKERS {
		hard_error(fmt.tprintf("AOC_WORKERS=%d is outside 0 - %d (MAX_WORKERS)", requested_count, MAX_WORKERS))
	}
	return requested_count
}

// Queue a task. With a group, job_group_wait(&group) waits for it.
job_submit :: proc(procedure: Job_Procedure, data: rawptr, group: ^Job_Group = nil) {
	profiler_scope()

	job := Job{procedure = procedure, data = data, group = group}
	if group != nil do sync.atomic_add(&group.pending_count, 1)

	if thread_pool.worker_count == 0 {
		job_run(job)
		return
	}
	sync.mutex_lock(&thread_pool.lock)
	if thread_pool.queue_count >= JOB_QUEUE_CAPACITY {
		sync.mutex_unlock(&thread_pool.lock)
		job_run(job)
		return
	}
	queue_index := (thread_pool.queue_head + thread_pool.queue_count) % JOB_QUEUE_CAPACITY
	thread_pool.queue[queue_index] = job
	thread_pool.queue_count += 1
	sync.cond_signal(&thread_pool.wake_signal)
	sync.mutex_unlock(&thread_pool.lock)
}

// Wait until every task of the group has finished, running queued tasks
// meanwhile.
job_group_wait :: proc(group: ^Job_Group) {
	profiler_scope()

	spin_count := 0
	for sync.atomic_load(&group.pending_count) > 0 {
		if job, job_found := job_pop(); job_found {
			job_run(job)
			spin_count = 0
			continue
		}
		// Nothing left to run here: the group's last tasks are on workers.
		// Spin a little, then give the core away now and then.
		spin_count += 1
		if spin_count < 256 do sync.cpu_relax()
		else do thread.yield()
	}
}

Parallel_For_Chunk :: struct {
	procedure:   Job_Range_Procedure,
	data:        rawptr,
	first_index: int,
	end_index:   int,
}

// procedure(data, first_index, end_index) for each chunk of 0 ..< item_count,
// in parallel; returns when they are all done. Chunk k covers
// k * chunk_size ..< (k + 1) * chunk_size, so first_index / chunk_size is the
// chunk's number (for a per-chunk result).
job_parallel_for :: proc(item_count, chunk_size: int, procedure: Job_Range_Procedure, data: rawptr) {
	profiler_scope()

	if item_count < 0 do hard_error(fmt.tprintf("job_parallel_for: item_count %d is negative", item_count))
	if chunk_size < 1 do hard_error(fmt.tprintf("job_parallel_for: chunk_size %d is less than 1", chunk_size))
	if item_count == 0 do return
	chunk_count := (item_count + chunk_size - 1) / chunk_size
	if thread_pool.worker_count == 0 || chunk_count == 1 {
		procedure(data, 0, item_count)
		return
	}
	group: Job_Group
	chunks := make([]Parallel_For_Chunk, chunk_count, context.temp_allocator)
	for chunk_index in 0 ..< chunk_count {
		chunks[chunk_index] = Parallel_For_Chunk {
			procedure   = procedure,
			data        = data,
			first_index = chunk_index * chunk_size,
			end_index   = min((chunk_index + 1) * chunk_size, item_count),
		}
		// (&chunks[...] and &group stay valid: this proc waits for the tasks below,
		// so the rawptr cast tells the compiler that's intended.)
		job_submit(parallel_for_chunk_run, &chunks[chunk_index], (^Job_Group)(rawptr(&group)))
	}
	job_group_wait(&group)
}

@(private = "file")
parallel_for_chunk_run :: proc(data: rawptr) {
	profiler_scope()

	chunk := (^Parallel_For_Chunk)(data)
	chunk.procedure(chunk.data, chunk.first_index, chunk.end_index)
}

// Each thread's tasks and time in them (dev builds: printed before the profile).
thread_pool_report :: proc() {
	profiler_scope()

	when PROFILE {
		fmt.println()
		fmt.printfln("--- threads (%d workers) ---", thread_pool.worker_count)
		fmt.printfln("%-16s %10s %12s", "thread", "tasks", "busy ms")
		for stats_slot in 0 ..= thread_pool.worker_count {
			worker_stats := thread_pool.worker_stats[stats_slot]
			thread_name := stats_slot == 0 ? "main" : fmt.tprintf("worker %d", stats_slot - 1)
			fmt.printfln("%-16s %10d %12.3f", thread_name, worker_stats.tasks_run,
				time.duration_milliseconds(worker_stats.busy_duration))
		}
	}
}

@(private = "file")
job_worker_main :: proc(worker_thread: ^thread.Thread) {
	profiler_scope() // (this worker's whole life: mostly waiting for tasks)

	job_stats_slot = worker_thread.user_index + 1
	for {
		sync.mutex_lock(&thread_pool.lock)
		for thread_pool.queue_count == 0 && !thread_pool.quitting {
			sync.cond_wait(&thread_pool.wake_signal, &thread_pool.lock)
		}
		if thread_pool.queue_count == 0 {
			// Quitting, and nothing left to run.
			sync.mutex_unlock(&thread_pool.lock)
			break
		}
		job := job_take_head_locked()
		sync.mutex_unlock(&thread_pool.lock)

		job_run(job)
		free_all(context.temp_allocator) // (rule: a task's temp memory doesn't outlive it)
	}
}

// The next queued task, if there is one.
@(private = "file")
job_pop :: proc() -> (job: Job, job_found: bool) {
	profiler_scope()

	sync.mutex_lock(&thread_pool.lock)
	defer sync.mutex_unlock(&thread_pool.lock)
	if thread_pool.queue_count == 0 do return {}, false
	return job_take_head_locked(), true
}

// (thread_pool.lock held.)
@(private = "file")
job_take_head_locked :: proc() -> Job {
	profiler_scope()

	job := thread_pool.queue[thread_pool.queue_head]
	thread_pool.queue_head = (thread_pool.queue_head + 1) % JOB_QUEUE_CAPACITY
	thread_pool.queue_count -= 1
	return job
}

@(private = "file")
job_run :: proc(job: Job) {
	profiler_scope()

	start_tick := time.tick_now()
	job.procedure(job.data)
	if job.group != nil do sync.atomic_sub(&job.group.pending_count, 1)

	worker_stats := &thread_pool.worker_stats[job_stats_slot] // (this thread's own line)
	worker_stats.tasks_run += 1
	worker_stats.busy_duration += time.tick_since(start_tick)
}

# Advent of Code 2026 – Odin template

One folder per puzzle (`1a`, `1b`, `2a`, ...). Copy this folder to start a new puzzle; the scripts name the exe after the folder (`build\aoc_1a.exe`), so nothing needs renaming.

## Requirements

### To build

| What | Version | Why |
|---|---|---|
| **Windows** | 10 or 11, 64-bit | The scripts are `.cmd` files; the builds are 64-bit Windows exes. |
| **Odin** | Tested with **dev-2026-10** | The compiler. `odin` must be on your `PATH`: the scripts call it by name. Check with `odin version`. Older releases may fail to build: `core:os` (used by `file_reader.odin`) changed during 2026. |
| **Visual Studio Build Tools** (or Visual Studio) | 2022 or newer, with the **"Desktop development with C++"** workload | Odin uses Microsoft's linker (`link.exe`) and the **Windows SDK** libraries from it. Odin finds them itself, so you don't need a Developer Command Prompt. |

Nothing else is needed: no Python, no extra Odin packages (only `core:` and `base:`).

### To run

**Nothing extra; no Visual C++ Redistributable.** Odin links the C runtime into the exe (`libcmt` and `libucrt.lib`, the static versions), so the exe doesn't load `VCRUNTIME140.dll`. It runs on any 64-bit Windows 10 or 11.

### Optional

**A debugger** for `run_dev.cmd` builds (they have debug info: `build\aoc_<folder>_dev.pdb`): e.g. the RAD Debugger or Visual Studio.

## Running it

| Script | What it does |
|---|---|
| `run.cmd [input]` | Optimised build (`-o:speed`, no profiler), then runs it. |
| `run_dev.cmd [input]` | Unoptimised build with debug info and the profiler, then runs it and prints the thread and profile tables. |
| `build.cmd` | The optimised build only. |

- `[input]` is the input file; without it, `input.txt` in this folder is read.
- Each script empties `build\` first, so nothing stale is ever left in it.
- **Workers:** 0 by default (everything on the main thread). Set `AOC_WORKERS` to use threads once a puzzle's work has been split up for them (see [The thread pool](#the-thread-pool-thread_poolodin)):
  ```
  set AOC_WORKERS=4      & rem 4 worker threads (0 - 32)
  set AOC_WORKERS=auto   & rem physical cores - 1
  set AOC_WORKERS=       & rem back to 0
  ```

## The files

| File | What's in it |
|---|---|
| `main.odin` | The entry point (`main`), the puzzle's own types and limits, parsing and solving. **The file you change each day.** |
| `file_reader.odin` | `read_lines` / `read_text`: the input file as lines or as one string. |
| `thread_pool.odin` | Worker threads: `job_parallel_for`, `job_submit`, `job_group_wait`. |
| `fixed_memory_pool.odin` | `Fixed_Memory_Pool`: one big block of slots, allocated up front. |
| `cacheline.odin` | `CACHE_LINE`, `Cache_Line_Int`, and the rule for data that threads write side by side. |
| `profile.odin` | The profiler: `profiler_scope()` and the report. |
| `hard_error.odin` | `hard_error(message)`: print and stop. |

## The entry point and the flow

`main` in `main.odin` is the entry point:

```odin
main :: proc() {
	profiler_begin()          // measure the profiler's own cost; start the wall clock
	thread_pool_init()        // start the workers (AOC_WORKERS; 0 by default)

	path := len(os.args) > 1 ? os.args[1] : "input.txt"
	run(path)                 // the puzzle

	thread_pool_shutdown()    // stop the workers before reporting
	thread_pool_report()      // dev builds: each thread's tasks and busy time
	profiler_report()         // dev builds: the profile table
}
```

`run` does the puzzle: set up the pool, read the lines, `parse_lines` (every line into a `Line_Record`, in parallel), then `solve` (in parallel, per-chunk sums added up in order) and print the answer.

**Each day, change the section at the top of `main.odin`:**
- `Line_Record`: what one parsed line holds.
- `parse_line`: one line of text into one `Line_Record`.
- `solve` / `solve_record_range`: the answer from the records.
- `MAX_INPUT_LINES` if an input could be longer (going past it is a hard error that says so).

## Coding Guidelines

- **Hard errors, not warnings.** Anything unexpected (a bad setting, a missing or empty file, a full pool, a bad argument) calls `hard_error`, which prints the message and exits with code 3. Never a warning that carries on, a silent fallback or a clamp.
  ```odin
  if len(lines) == 0 do hard_error(fmt.tprintf("%s has no lines - the wrong file?", path))
  ```
- **Every proc starts with `profiler_scope()`** (see [The profiler](#the-profiler-profileodin)).
- **Descriptive names:** full words, no single letters or abbreviations.
- **Every assert has a comment above it saying why it's needed.**

## The thread pool (`thread_pool.odin`)

Worker threads, started once by `thread_pool_init`. Work is handed to them as small tasks.

### `job_parallel_for`: the usual way

Splits `0 ..< item_count` into chunks of `chunk_size`, runs `procedure(data, first_index, end_index)` once per chunk on the workers, and returns once every chunk is done. The calling thread runs chunks too while it waits.

```odin
Parse_Job_Data :: struct {
	lines:   []string,      // read only while the tasks run
	records: []Line_Record, // each task writes only its own range
}

parse_line_range :: proc(data: rawptr, first_index, end_index: int) {
	profiler_scope()

	parse_job_data := (^Parse_Job_Data)(data)
	for line_index in first_index ..< end_index {
		parse_job_data.records[line_index] = parse_line(parse_job_data.lines[line_index])
	}
}

// in the caller:
parse_job_data := Parse_Job_Data{lines = lines, records = records}
job_parallel_for(len(lines), PARSE_CHUNK_LINES, parse_line_range, &parse_job_data)
// every record is filled here
```

- Chunk `k` covers `k * chunk_size ..< (k + 1) * chunk_size`, so `first_index / chunk_size` is the chunk's number. Use it to give each chunk its own result slot (next example).
- **Chunk size:** big enough that a task is worth handing to a thread (thousands of cheap lines, not one), small enough that every worker gets several chunks.
- With 0 workers, or only one chunk, it simply calls `procedure(data, 0, item_count)` on the calling thread.

### Per-chunk results, combined in order

When each chunk produces a value (a sum, a count, a best score), give every chunk its own slot, cache-line aligned, and combine them on the calling thread afterwards, in chunk order:

```odin
Chunk_Sum :: struct #align(CACHE_LINE) {
	value: int,
}

Solve_Job_Data :: struct {
	records:    []Line_Record,
	chunk_sums: []Chunk_Sum, // one per chunk: each task writes only its own
}

solve_record_range :: proc(data: rawptr, first_index, end_index: int) {
	profiler_scope()

	solve_job_data := (^Solve_Job_Data)(data)
	chunk_sum := &solve_job_data.chunk_sums[first_index / SOLVE_CHUNK_RECORDS]
	for record in solve_job_data.records[first_index:end_index] {
		chunk_sum.value += record.character_count + record.digit_sum
	}
}

// in the caller:
chunk_count := (len(records) + SOLVE_CHUNK_RECORDS - 1) / SOLVE_CHUNK_RECORDS
solve_job_data := Solve_Job_Data {
	records    = records,
	chunk_sums = make([]Chunk_Sum, chunk_count, context.temp_allocator),
}
job_parallel_for(len(records), SOLVE_CHUNK_RECORDS, solve_record_range, &solve_job_data)
total := 0
for chunk_sum in solve_job_data.chunk_sums do total += chunk_sum.value // in order: same answer for any worker count
```

### `job_submit` and `job_group_wait`: different tasks at once

For a few tasks that aren't one loop split into chunks:

```odin
Word_Count_Job :: struct {
	lines:      []string, // read only
	word_count: int,      // this task's own result
}

count_words :: proc(data: rawptr) {
	profiler_scope()

	word_count_job := (^Word_Count_Job)(data)
	word_count := 0 // count in a local, write the result once at the end
	for line in word_count_job.lines do word_count += len(strings.fields(line, context.temp_allocator))
	word_count_job.word_count = word_count
}

// in the caller:
half := len(lines) / 2
first_half_job  := Word_Count_Job{lines = lines[:half]}
second_half_job := Word_Count_Job{lines = lines[half:]}
group: Job_Group
// (rawptr(...) tells the compiler that passing stack variables is intended:
// they stay valid because job_group_wait below waits for the tasks.)
job_submit(count_words, rawptr(&first_half_job), (^Job_Group)(rawptr(&group)))
job_submit(count_words, rawptr(&second_half_job), (^Job_Group)(rawptr(&group)))
job_group_wait(&group) // runs queued tasks itself while it waits
total_words := first_half_job.word_count + second_half_job.word_count
```

- `data` points at anything you like. Pointers to the caller's local variables are fine because the caller waits before they go out of scope; without the `rawptr(...)` casts the compiler warns that they might outlive the proc.
- A task can submit and wait for tasks of its own: the waiting thread runs queued tasks, so it never deadlocks.
- Each worker's `context.temp_allocator` is cleared after every task, so nothing allocated there may outlive the task.

### The task rules

1. A task **reads** only data nobody changes while the tasks run, and **writes** only its own output (its own slots, its own chunk's result).
2. Results are **combined on the calling thread afterwards, in index order**, so the answer is the same for 0, 1 or 32 workers. Check it: run with `AOC_WORKERS=0` and `AOC_WORKERS=auto` and compare.
3. Results that different tasks write **side by side** are `#align(CACHE_LINE)` (see [Cache lines](#cache-lines-cachelineodin)).

## The fixed memory pool (`fixed_memory_pool.odin`)

`Fixed_Memory_Pool(T, CAPACITY)` is `CAPACITY` slots of type `T` in one block, allocated **once** at the start, straight from the OS. Windows only gives RAM for pages that are actually written, so a generous capacity costs address space, not memory. Slots never move and are never freed one at a time; going past the capacity is a hard error that names the pool.

AoC inputs are lines of one fixed structure, so one pool of parsed lines covers most puzzles.

### Declaring and setting up

```odin
MAX_INPUT_LINES :: 1 << 20   // 1,048,576 lines

Line_Record :: struct {
	text:            string,
	character_count: int,
	digit_sum:       int,
}

line_record_pool: Fixed_Memory_Pool(Line_Record, MAX_INPUT_LINES)

// once, before using it (in run):
fixed_memory_pool_init(&line_record_pool, "line records (MAX_INPUT_LINES)")
```

The name is what the "pool is full" error shows, so include the limit to raise.

### Taking slots

```odin
// Many slots at once - then fill them in parallel by index (records[index] is always lines[index]):
records := fixed_memory_pool_take_many(&line_record_pool, len(lines))
job_parallel_for(len(lines), PARSE_CHUNK_LINES, parse_line_range, &parse_job_data)

// One slot at a time (safe from any thread; zeroed):
record := fixed_memory_pool_take(&line_record_pool)
record^ = parse_line(line)
```

- Prefer `fixed_memory_pool_take_many` on the calling thread and filling by index: the order is fixed. `fixed_memory_pool_take` from several threads works, but the slot order then depends on timing.
- Slots come back zeroed.

### Reading, resetting, releasing

```odin
all_records := fixed_memory_pool_items(&line_record_pool) // every slot taken so far, in order

fixed_memory_pool_reset(&line_record_pool)   // empty it again (the used slots zeroed): e.g. part 2 with a second input
fixed_memory_pool_release(&line_record_pool) // give the block back to the OS (optional: exiting does it too)
```

### A second pool

For a second kind of fixed-size data (e.g. a grid's cells, or the pieces each line splits into), add another pool the same way, with its own limit:

```odin
MAX_GRID_CELLS :: 1 << 22

Grid_Cell :: struct {
	height:  u8,
	visited: bool,
}

grid_cell_pool: Fixed_Memory_Pool(Grid_Cell, MAX_GRID_CELLS)
```

## Cache lines (`cacheline.odin`)

A CPU core moves memory in 64-byte **cache lines**. If two threads write *different* values that happen to sit on the *same* line, every write pulls the whole line away from the other core, so they slow each other down as if they shared the data. This is **false sharing**. The program still gives the right answer, which is why it's easy to miss; it just gets slower as you add workers.

**The rule:** data that different threads **write**, side by side (one per worker, one per task or chunk, or a counter every thread updates), is its own type with `#align(CACHE_LINE)`. That pads every value out to whole cache lines, so no two share one. Data that threads only **read** can share lines freely.

### A per-chunk or per-worker result

```odin
Chunk_Sum :: struct #align(CACHE_LINE) {
	value: int,
}
// Why: neighbouring chunks run on different workers at the same time and each
// writes its own Chunk_Sum once per record. Without the #align, 8 of these
// (8 bytes each) would share one 64-byte line. Losing the #align still gives
// the right answer, just slower, so this makes it a build error instead.
#assert(align_of(Chunk_Sum) >= CACHE_LINE && size_of(Chunk_Sum) % CACHE_LINE == 0)
```

- **Every aligned type gets that `#assert`, with a comment saying why.** The check means: the type starts on a new line (`align_of`) and its size is whole lines, so the next one starts on a new line too (`size_of`).
- Odin's heap respects the alignment, so `make([]Chunk_Sum, count)` and `new(Chunk_Sum)` keep it.

### A counter every thread updates

```odin
lines_with_errors: Cache_Line_Int // an int alone on its own cache line

// in any task:
sync.atomic_add(&lines_with_errors.value, 1)
```

`Fixed_Memory_Pool` uses one for its `used_count`, so taking slots from many threads doesn't slow down the threads reading the pool's other fields.

### When you don't need it

- Data every thread only **reads** (the input lines, the parsed records while solving).
- A result a task writes **once**, at the end, after counting in a local variable (like `count_words` above). Aligning still costs nothing worth worrying about, so when in doubt, align.
- Big per-task arrays: neighbouring tasks only meet at the edges, so at most one line is shared.

`cache_same_line(first_address, second_address)` tells you whether two addresses share a line, for checking a layout by hand.

## The profiler (`profile.odin`)

On in `run_dev.cmd` builds; in `run.cmd` / `build.cmd` builds every call compiles to nothing.

```odin
my_proc :: proc() {
	profiler_scope() // times this whole proc, named after it; ends when the proc returns
	...
	{
		profiler_scope("my_proc: sorting") // times just this block, under its own name
		slice.sort(values)
	}
}
```

At exit it prints, per scope: calls, total, average, worst, share of the wall time, and how many threads ran it. Times include whatever the scope calls. With workers, totals add up every thread's time, so a share can pass 100%.

The last line is **the profiler's own cost**: scopes run × what one scope costs (measured at startup). If a row's total is close to its calls × that cost, the row is mostly the profiler, not the code. Very small procs called per line (like `parse_line`) are the usual case; their own time is better judged from the parent's total.

## Reading the input (`file_reader.odin`)

```odin
lines, read_ok := read_lines(path)  // \n or \r\n; no trailing empty line
if !read_ok do hard_error("File read failed. Bad!")

text, text_ok := read_text(path)    // the whole file as one string
```

The lines point into the file's buffer (no copies). Nothing is freed; the OS takes it all back when the program exits.

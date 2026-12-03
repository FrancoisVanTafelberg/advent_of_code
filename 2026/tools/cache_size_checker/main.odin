package cache_size_checker

/*
    CACHE SIZE CHECKER: how much memory an input file's data takes when every
    line is parsed into Odin types - stored one line after another (one array
    of structs), or one array per element (struct of arrays) - and which CPU
    cache level each arrangement fits in.

        cache_size_checker <input file> <type> [<type> ...] [options]

        cache_size_checker input.txt i32
        cache_size_checker input.txt i32 i16 u8
        cache_size_checker input.txt [8]u8 skip u16 --separators=" ->"
        cache_size_checker input.txt u8...                (any number of u8s a line)

    Each line is split into elements at the separators (default: space, tab
    and comma; repeated separators count as one), and element N is stored as
    the Nth type. A type ending in "..." (or followed by "...") is used for
    every remaining element of a line, so lines may have different lengths.
    The types: element_types.odin, or --help.

    Options:
      --separators=<characters>   split at these characters instead (\t = tab)
      --layout=both|sequential|separate   which arrangement(s) to report (default: both)
      --no-cache                  don't read the CPU's cache sizes

    Every problem is a hard error (exit code 3): a value that doesn't fit its
    type, a line with the wrong number of elements, an empty line, a bad option.
*/

import "core:fmt"
import "core:os"
import "core:strings"

DEFAULT_SEPARATORS :: " \t,"

Layout_Choice :: enum {
	Both,
	Sequential,
	Separate,
}

Options :: struct {
	input_path:    string,
	element_types: [dynamic]Element_Type,
	separators:    string,
	layout_choice: Layout_Choice,
	read_caches:   bool,
}

// What was found in the input: the line count, each column's statistics.
Scan_Result :: struct {
	line_count:              int,
	fixed_element_count:     int, // types before the repeating one (all of them without "...")
	repeated_element_count:  int, // "...": how many elements in all lines used the repeating type
	minimum_elements_a_line: int,
	maximum_elements_a_line: int,
	column_statistics:       [dynamic]Column_Statistics, // one per type typed (the repeating type's covers all its elements)
	sequential_bytes_by_line_layout: int, // "...": every element placed one after another at its alignment, line after line
	sequential_bytes_packed:         int, // ... with no padding at all
}

main :: proc() {
	options := parse_arguments()

	file_bytes, read_error := os.read_entire_file_from_path(options.input_path, context.allocator)
	if read_error != nil do hard_error(fmt.tprintf("could not read %q: %v", options.input_path, read_error))

	scan_result := scan_input(string(file_bytes), options)

	cache_levels: Cache_Levels
	if options.read_caches do cache_levels = read_cache_levels()

	print_report(options, scan_result, cache_levels)
}

parse_arguments :: proc() -> Options {
	options := Options{separators = DEFAULT_SEPARATORS, layout_choice = .Both, read_caches = true}
	arguments := os.args[1:]
	for argument in arguments {
		if argument == "--help" || argument == "-h" || argument == "/?" {
			print_help()
			os.exit(0)
		}
	}
	if len(arguments) < 2 {
		print_help()
		hard_error("give an input file and at least one type")
	}

	for argument in arguments {
		switch {
		case strings.has_prefix(argument, "--separators="):
			separators := argument[len("--separators="):]
			separators, _ = strings.replace_all(separators, "\\t", "\t")
			if separators == "" do hard_error("--separators= needs at least one character")
			for byte_index in 0 ..< len(separators) {
				if separators[byte_index] >= 0x80 do hard_error("--separators: only ASCII characters can be separators")
			}
			options.separators = separators
		case strings.has_prefix(argument, "--layout="):
			switch argument[len("--layout="):] {
			case "both":       options.layout_choice = .Both
			case "sequential": options.layout_choice = .Sequential
			case "separate":   options.layout_choice = .Separate
			case:              hard_error(fmt.tprintf("%q: --layout is both, sequential or separate", argument))
			}
		case argument == "--no-cache":
			options.read_caches = false
		case strings.has_prefix(argument, "--"):
			hard_error(fmt.tprintf("%q is not an option - see --help", argument))
		case options.input_path == "":
			options.input_path = argument
		case argument == "...":
			if len(options.element_types) == 0 do hard_error("\"...\" must follow a type: it repeats the type before it")
			options.element_types[len(options.element_types) - 1].repeats = true
		case strings.has_suffix(argument, "..."):
			element_type := parse_element_type(argument[:len(argument) - 3])
			element_type.repeats = true
			append(&options.element_types, element_type)
		case:
			append(&options.element_types, parse_element_type(argument))
		}
	}

	if len(options.element_types) == 0 do hard_error("give at least one type after the input file")
	for element_type, type_index in options.element_types {
		if element_type.repeats && type_index != len(options.element_types) - 1 {
			hard_error(fmt.tprintf("only the last type can repeat (\"...\"): %s is followed by more types", element_type.name))
		}
	}
	every_type_is_skip := true
	for element_type in options.element_types do if element_type.kind != .Skip do every_type_is_skip = false
	if every_type_is_skip do hard_error("every type is skip: nothing would be stored")
	return options
}

scan_input :: proc(text: string, options: Options) -> Scan_Result {
	type_count := len(options.element_types)
	last_type := options.element_types[type_count - 1]
	scan_result := Scan_Result {
		fixed_element_count     = type_count - 1 if last_type.repeats else type_count,
		minimum_elements_a_line = max(int),
	}
	for _ in 0 ..< type_count do append(&scan_result.column_statistics, column_statistics_init())

	remaining_text := text
	line_number := 0
	tokens := make([dynamic]string, 0, 64)
	for line in strings.split_lines_iterator(&remaining_text) {
		line_number += 1
		line_text := strings.trim_right(line, "\r")
		if strings.trim_space(line_text) == "" {
			hard_error(fmt.tprintf("line %d is empty: an input with several sections (split by an empty line) isn't supported - check each section as its own file", line_number))
		}

		clear(&tokens)
		split_into_elements(line_text, options.separators, &tokens)
		element_count := len(tokens)
		if last_type.repeats {
			if element_count < scan_result.fixed_element_count {
				hard_error(fmt.tprintf("line %d has %s, fewer than the %s before the repeating one: %q",
					line_number, plural(element_count, "element"), plural(scan_result.fixed_element_count, "type"), line_text))
			}
		} else if element_count != type_count {
			hard_error(fmt.tprintf("line %d has %s but %s given: %q (separators: %q)",
				line_number, plural(element_count, "element"), fmt.tprintf("%d %s", type_count, "type was" if type_count == 1 else "types were"), line_text, options.separators))
		}

		for token, element_index in tokens {
			type_index := min(element_index, type_count - 1)
			check_element(token, options.element_types[type_index], line_number, element_index + 1, &scan_result.column_statistics[type_index])
		}

		scan_result.minimum_elements_a_line = min(scan_result.minimum_elements_a_line, element_count)
		scan_result.maximum_elements_a_line = max(scan_result.maximum_elements_a_line, element_count)
		if last_type.repeats {
			scan_result.repeated_element_count += element_count - scan_result.fixed_element_count
			// One array, line after line: each element at its own alignment.
			for element_index in 0 ..< element_count {
				element_type := options.element_types[min(element_index, type_count - 1)]
				if element_type.kind == .Skip do continue
				scan_result.sequential_bytes_by_line_layout = align_up(scan_result.sequential_bytes_by_line_layout, element_type.alignment) + element_type.size
				scan_result.sequential_bytes_packed += element_type.size
			}
		}
	}
	scan_result.line_count = line_number
	if line_number == 0 do hard_error(fmt.tprintf("%s has no lines", options.input_path))
	return scan_result
}

// Split a line at any of the separator characters; empty pieces (repeated
// separators) are dropped.
split_into_elements :: proc(line_text, separators: string, tokens: ^[dynamic]string) {
	element_start := -1
	for byte_index in 0 ..< len(line_text) {
		is_separator := strings.index_byte(separators, line_text[byte_index]) >= 0
		if is_separator {
			if element_start >= 0 do append(tokens, line_text[element_start:byte_index])
			element_start = -1
		} else if element_start < 0 {
			element_start = byte_index
		}
	}
	if element_start >= 0 do append(tokens, line_text[element_start:])
}

align_up :: proc(byte_offset, alignment: int) -> int {
	if alignment <= 1 do return byte_offset
	return (byte_offset + alignment - 1) / alignment * alignment
}

print_help :: proc() {
	fmt.println(`cache_size_checker - how much memory an input's data takes in Odin types, and which cache it fits in

  cache_size_checker <input file> <type> [<type> ...] [options]

  One type per element of a line, in order. A last type ending in "..." repeats
  for the rest of each line (lines of different lengths).

  Types:
    integers  i8 i16 i32 i64 i128 int  u8 u16 u32 u64 u128 uint uintptr byte
              and i16le i16be ... u128le u128be (decimal, or 0x / 0b / 0o)
    floats    f16 f32 f64 and their le / be variants
    booleans  bool b8 b16 b32 b64 (1 0 true false t f)
    text      rune (one character), string, cstring, [N]u8 / [N]byte, [N]rune
    skip      an element that isn't stored

  Options:
    --separators=<characters>   split lines at these (default: space, tab, comma; \t = tab)
    --layout=both|sequential|separate   what to report (default: both)
    --no-cache                  don't read the CPU's cache sizes

  Examples:
    cache_size_checker input.txt i32
    cache_size_checker input.txt i32 i16 u8
    cache_size_checker input.txt [8]u8 skip u16 "--separators= ->"
    cache_size_checker input.txt u8...`)
}

package cache_size_checker

import "core:fmt"
import "core:slice"
import "core:strings"

// One field of the sequential layout's struct.
Struct_Field :: struct {
	element_number: int, // 1-based position in the line
	element_type:   Element_Type,
}

print_report :: proc(options: Options, scan_result: Scan_Result, cache_levels: Cache_Levels) {
	type_count := len(options.element_types)
	has_repeating_type := options.element_types[type_count - 1].repeats

	// --- What was read ---
	fmt.printfln("cache_size_checker: %s", options.input_path)
	type_names := make([dynamic]string, 0, type_count, context.temp_allocator)
	for element_type in options.element_types {
		append(&type_names, fmt.tprintf("%s%s", element_type.name, "..." if element_type.repeats else ""))
	}
	fmt.printfln("  %s lines; types: %s; separators: %q", format_thousands(scan_result.line_count), strings.join(type_names[:], " ", context.temp_allocator), options.separators)
	if has_repeating_type {
		fmt.printfln("  %d to %d elements a line (%s elements stored as %s in all)", scan_result.minimum_elements_a_line,
			scan_result.maximum_elements_a_line, format_thousands(scan_result.repeated_element_count), options.element_types[type_count - 1].name)
	}

	// --- Each element ---
	fmt.println()
	fmt.println("Elements")
	fmt.printfln("  %-8s %-10s %6s  %-34s %s", "element", "type", "bytes", "values seen", "smallest type that holds them")
	for element_type, type_index in options.element_types {
		column_statistics := scan_result.column_statistics[type_index]
		element_label := fmt.tprintf("%d%s", type_index + 1, "..." if element_type.repeats else "")
		size_text := "-" if element_type.kind == .Skip else fmt.tprintf("%d", element_type.size)
		fmt.printfln("  %-8s %-10s %6s  %-34s %s", element_label, element_type.name, size_text,
			values_seen_text(element_type, column_statistics), smallest_fitting_types(element_type, column_statistics))
	}

	// --- The caches ---
	fmt.println()
	line_size := 64
	if cache_levels.detected {
		line_size = cache_levels.line_size
		fmt.printfln("CPU caches: L1 data %s (each core), L2 %s (each core), L3 %s (shared); %d-byte cache lines",
			format_short_size(cache_levels.level_bytes[0]), format_short_size(cache_levels.level_bytes[1]),
			format_short_size(cache_levels.level_bytes[2]), line_size)
		fmt.println("  (\"fits in\": the smallest cache that holds it alone - the program's other data competes for the same space)")
	} else {
		fmt.println("CPU caches: not read (--no-cache); cache lines counted as 64 bytes")
	}

	sequential_total := 0
	separate_total := 0
	separate_total_cache_lines := 0
	text_outside_bytes := 0
	for element_type, type_index in options.element_types {
		if element_type.kind == .String || element_type.kind == .C_String {
			text_outside_bytes += scan_result.column_statistics[type_index].total_text_bytes
		}
	}
	line_starts_bytes := scan_result.line_count * size_of(u32)

	// --- Sequential: one array, line after line ---
	if options.layout_choice != .Separate {
		fmt.println()
		fmt.println("SEQUENTIAL - one array, each line's elements together: [line 1: all elements][line 2: all elements]...")
		if !has_repeating_type {
			fields := make([dynamic]Struct_Field, 0, type_count, context.temp_allocator)
			for element_type, type_index in options.element_types {
				if element_type.kind != .Skip do append(&fields, Struct_Field{element_number = type_index + 1, element_type = element_type})
			}
			struct_size, struct_alignment := print_struct_layout(fields[:], "  As an Odin struct (fields in the order typed):")
			sequential_total = struct_size * scan_result.line_count
			print_total_line(fmt.tprintf("%d bytes x %s lines", struct_size, format_thousands(scan_result.line_count)), sequential_total, line_size, cache_levels)

			packed_size := 0
			for field in fields do packed_size += field.element_type.size
			if packed_size < struct_size {
				fmt.printfln("  As a #packed struct (no padding; slower to read a field that straddles its alignment): %d bytes", packed_size)
				print_total_line(fmt.tprintf("%d bytes x %s lines", packed_size, format_thousands(scan_result.line_count)), packed_size * scan_result.line_count, line_size, cache_levels)
			}

			// Largest alignment first usually leaves the least padding.
			reordered_fields := slice.clone(fields[:], context.temp_allocator)
			slice.stable_sort_by(reordered_fields, proc(first_field, second_field: Struct_Field) -> bool {
				return first_field.element_type.alignment > second_field.element_type.alignment
			})
			reordered_size := 0
			{
				byte_offset := 0
				for field in reordered_fields do byte_offset = align_up(byte_offset, field.element_type.alignment) + field.element_type.size
				reordered_size = align_up(byte_offset, struct_alignment)
			}
			if reordered_size < struct_size {
				fmt.println()
				print_struct_layout(reordered_fields, "  Reordered, largest alignment first (less padding):")
				print_total_line(fmt.tprintf("%d bytes x %s lines", reordered_size, format_thousands(scan_result.line_count)), reordered_size * scan_result.line_count, line_size, cache_levels)
			}
		} else {
			fmt.println("  Lines have different lengths, so there is no struct: every element is placed one after another at its alignment.")
			sequential_total = scan_result.sequential_bytes_by_line_layout + line_starts_bytes
			print_total_line("the elements", scan_result.sequential_bytes_by_line_layout, line_size, cache_levels)
			if scan_result.sequential_bytes_packed < scan_result.sequential_bytes_by_line_layout {
				print_total_line("... packed, no padding", scan_result.sequential_bytes_packed, line_size, cache_levels)
			}
			print_total_line(fmt.tprintf("+ where each line starts (u32 x %s lines)", format_thousands(scan_result.line_count)), line_starts_bytes, line_size, cache_levels)
			sequential_total_cache_lines := cache_line_count(scan_result.sequential_bytes_by_line_layout, line_size) + cache_line_count(line_starts_bytes, line_size)
			print_total_line("all together (two arrays)", sequential_total, line_size, cache_levels, sequential_total_cache_lines)
		}
	}

	// --- Separate: one array per element ---
	if options.layout_choice != .Sequential {
		fmt.println()
		fmt.println("SEPARATE - one array per element: [element 1 of every line][element 2 of every line]...")
		fmt.printfln("  %-30s %12s %6s  %-26s %12s  %s", "array", "count", "bytes", "array size", "cache lines", "fits in")
		for element_type, type_index in options.element_types {
			if element_type.kind == .Skip do continue
			element_count := scan_result.line_count
			array_label := fmt.tprintf("element %d: %s", type_index + 1, element_type.name)
			if element_type.repeats {
				element_count = scan_result.repeated_element_count
				array_label = fmt.tprintf("elements %d...: %s (all lines)", type_index + 1, element_type.name)
			}
			array_bytes := element_count * element_type.size
			separate_total += array_bytes
			separate_total_cache_lines += cache_line_count(array_bytes, line_size)
			print_array_row(array_label, element_count, element_type.size, array_bytes, line_size, cache_levels)
		}
		if has_repeating_type {
			separate_total += line_starts_bytes
			separate_total_cache_lines += cache_line_count(line_starts_bytes, line_size)
			print_array_row("where each line starts: u32", scan_result.line_count, size_of(u32), line_starts_bytes, line_size, cache_levels)
		}
		print_total_line("all the arrays together", separate_total, line_size, cache_levels, separate_total_cache_lines)
		fmt.println("  (a loop that reads only some elements only touches their arrays: compare the rows above)")
	}

	// --- Text kept outside the arrays ---
	if text_outside_bytes > 0 {
		fmt.println()
		fmt.printfln("TEXT OUTSIDE THE ARRAYS - string / cstring point at their text elsewhere (e.g. the file's buffer): %s",
			format_size(text_outside_bytes))
		fmt.println("  (read whenever the text itself is read - not counted in the totals above)")
	}

	if options.layout_choice == .Both {
		fmt.println()
		fmt.printfln("SEQUENTIAL %s  vs  SEPARATE %s", format_size(sequential_total), format_size(separate_total))
	}
}

// The struct's fields, offsets and padding; returns its size and alignment.
print_struct_layout :: proc(fields: []Struct_Field, heading: string) -> (struct_size, struct_alignment: int) {
	fmt.println(heading)
	fmt.printfln("    %6s %6s %6s  %s", "offset", "size", "align", "field")
	byte_offset := 0
	struct_alignment = 1
	for field in fields {
		aligned_offset := align_up(byte_offset, field.element_type.alignment)
		if aligned_offset > byte_offset {
			fmt.printfln("    %6d %6d %6s  (padding: element %d needs alignment %d)", byte_offset, aligned_offset - byte_offset, "",
				field.element_number, field.element_type.alignment)
		}
		fmt.printfln("    %6d %6d %6d  element %d: %s", aligned_offset, field.element_type.size, field.element_type.alignment,
			field.element_number, field.element_type.name)
		byte_offset = aligned_offset + field.element_type.size
		struct_alignment = max(struct_alignment, field.element_type.alignment)
	}
	struct_size = align_up(byte_offset, struct_alignment)
	if struct_size > byte_offset {
		fmt.printfln("    %6d %6d %6s  (padding: the size rounds up to the struct's alignment, %d, so the next line's struct is aligned too)",
			byte_offset, struct_size - byte_offset, "", struct_alignment)
	}
	fmt.printfln("    size_of %d, align_of %d", struct_size, struct_alignment)
	return
}

// (cache_lines_override: the separate layout's total - each array starts on a
// new line, so its total is the sum of each array's lines, not bytes / 64.)
print_total_line :: proc(label: string, byte_count, line_size: int, cache_levels: Cache_Levels, cache_lines_override := 0) {
	cache_lines := cache_lines_override if cache_lines_override > 0 else cache_line_count(byte_count, line_size)
	fmt.printfln("  %-58s = %-26s %12s cache lines  %s", label, format_size(byte_count),
		format_thousands(cache_lines), fits_in_text(byte_count, cache_levels))
}

print_array_row :: proc(label: string, element_count, element_size, array_bytes, line_size: int, cache_levels: Cache_Levels) {
	fmt.printfln("  %-30s %12s %6d  %-26s %12s  %s", label, format_thousands(element_count), element_size, format_size(array_bytes),
		format_thousands(cache_line_count(array_bytes, line_size)), fits_in_text(array_bytes, cache_levels))
}

cache_line_count :: proc(byte_count, line_size: int) -> int {
	return (byte_count + line_size - 1) / line_size
}

fits_in_text :: proc(byte_count: int, cache_levels: Cache_Levels) -> string {
	if !cache_levels.detected do return ""
	level_names := [3]string{"fits in L1", "fits in L2", "fits in L3"}
	for level_bytes, level_index in cache_levels.level_bytes {
		if level_bytes > 0 && byte_count <= level_bytes do return level_names[level_index]
	}
	return "larger than L3: from RAM"
}

values_seen_text :: proc(element_type: Element_Type, column_statistics: Column_Statistics) -> string {
	if column_statistics.value_count == 0 do return "(none)"
	switch element_type.kind {
	case .Skip:
		return "(skipped)"
	case .Signed_Integer, .Unsigned_Integer:
		if column_statistics.has_huge_unsigned {
			return fmt.tprintf("up to %d", column_statistics.maximum_unsigned)
		}
		return fmt.tprintf("%d to %d", column_statistics.minimum_integer, column_statistics.maximum_integer)
	case .Float:
		return fmt.tprintf("%v to %v", column_statistics.minimum_float, column_statistics.maximum_float)
	case .Boolean:
		return "true / false"
	case .Rune, .String, .C_String, .Byte_Array, .Rune_Array:
		return fmt.tprintf("text, up to %s / %s", plural(column_statistics.maximum_text_bytes, "byte"), plural(column_statistics.maximum_text_runes, "character"))
	}
	return ""
}

// "1,234,567 B (1.18 MB)"; under 1 KB just "1,000 B".
format_size :: proc(byte_count: int) -> string {
	if byte_count < 1 << 10 do return fmt.tprintf("%s B", format_thousands(byte_count))
	return fmt.tprintf("%s B (%s)", format_thousands(byte_count), format_short_size(byte_count))
}

// 1 KB = 1024 bytes.
format_short_size :: proc(byte_count: int) -> string {
	switch {
	case byte_count >= 1 << 30: return fmt.tprintf("%.2f GB", f64(byte_count) / f64(1 << 30))
	case byte_count >= 1 << 20: return fmt.tprintf("%.2f MB", f64(byte_count) / f64(1 << 20))
	case byte_count >= 1 << 10: return fmt.tprintf("%.1f KB", f64(byte_count) / f64(1 << 10))
	}
	return fmt.tprintf("%d B", byte_count)
}

format_thousands :: proc(number: int) -> string {
	digits := fmt.tprintf("%d", number)
	if len(digits) <= 3 do return digits
	builder := strings.builder_make(context.temp_allocator)
	first_group_length := len(digits) % 3
	if first_group_length == 0 do first_group_length = 3
	strings.write_string(&builder, digits[:first_group_length])
	for group_start := first_group_length; group_start < len(digits); group_start += 3 {
		strings.write_byte(&builder, ',')
		strings.write_string(&builder, digits[group_start:group_start + 3])
	}
	return strings.to_string(builder)
}

// "1 byte", "2 bytes"
plural :: proc(count: int, singular_word: string) -> string {
	return fmt.tprintf("%d %s%s", count, singular_word, "" if count == 1 else "s")
}

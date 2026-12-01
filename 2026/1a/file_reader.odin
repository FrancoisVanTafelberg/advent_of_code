package main

import "core:fmt"
import "core:os"
import "core:strings"

// Reads a text file and splits it into lines (\n or \r\n; no trailing empty
// line). The lines point into the file's buffer, which is never freed - fine
// for a puzzle that reads its input once and exits. Pass
// context.temp_allocator (and free_all it) if you read many files.
read_lines :: proc(path: string, allocator := context.allocator) -> (lines: []string, ok: bool) {
	profiler_scope()

	text, read_ok := read_text(path, allocator)
	if !read_ok do return nil, false

	line_list := make([dynamic]string, 0, 256, allocator)
	remaining_text := text
	for line in strings.split_lines_iterator(&remaining_text) {
		append(&line_list, strings.trim_right(line, "\r"))
	}
	return line_list[:], true
}

// The whole file as one string (for puzzles whose input isn't line-based).
read_text :: proc(path: string, allocator := context.allocator) -> (text: string, ok: bool) {
	profiler_scope()

	file_bytes, read_error := os.read_entire_file_from_path(path, allocator)
	if read_error != nil {
		fmt.eprintfln("could not read %q: %v", path, read_error)
		return "", false
	}
	return string(file_bytes), true
}

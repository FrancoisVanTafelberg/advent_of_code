package cache_size_checker

/*
    THE ELEMENT TYPES: every Odin type an input element can be stored as, its
    size and alignment (from the compiler itself: size_of / align_of), and the
    check that an input element fits in it.

    Supported (the name as typed on the command line):
      * integers:  i8 i16 i32 i64 i128 int, u8 u16 u32 u64 u128 uint uintptr,
                   byte (= u8), and the byte-order variants i16le i16be ...
                   u128le u128be. Written as decimal, or 0x / 0b / 0o prefixed.
      * floats:    f16 f32 f64 and f16le f16be f32le f32be f64le f64be.
                   A whole number must be exactly representable; a fraction is
                   rounded to the nearest value (as any float literal is).
      * booleans:  bool b8 b16 b32 b64 - written 1 0 true false t f (any case
                   of true / false / t / f).
      * text:      rune        one character (4 bytes)
                   string      16 bytes (pointer + length) + its text elsewhere
                   cstring     8 bytes (pointer) + its text + a 0 byte elsewhere
                   [N]u8       N bytes inline (also [N]byte): text of at most N bytes
                   [N]rune     4 x N bytes inline: text of at most N characters
      * skip       an element that is in the input but not stored.

    Anything that doesn't fit - too big, negative for an unsigned type, not a
    number, text too long - is a hard error naming the line, the element, the
    value and the type's limits.
*/

import "base:intrinsics"
import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

Value_Kind :: enum {
	Signed_Integer,
	Unsigned_Integer,
	Float,
	Boolean,
	Rune,
	String,          // pointer + length inline, text elsewhere
	C_String,        // pointer inline, text + 0 byte elsewhere
	Byte_Array,      // [N]u8: text inline
	Rune_Array,      // [N]rune: text inline
	Skip,
}

Element_Type :: struct {
	name:             string,
	kind:             Value_Kind,
	size:             int, // bytes, as size_of gives it
	alignment:        int, // bytes, as align_of gives it
	minimum_signed:   i128, // Signed_Integer
	maximum_signed:   i128, // Signed_Integer
	maximum_unsigned: u128, // Unsigned_Integer
	mantissa_bits:    int,  // Float: whole numbers up to 2^mantissa_bits are exact
	array_count:      int,  // Byte_Array / Rune_Array: N
	repeats:          bool, // written with "...": this type for every remaining element of a line
}

// The type for a name typed on the command line ("i32", "[16]u8", "f64").
parse_element_type :: proc(type_name: string) -> Element_Type {
	switch type_name {
	case "i8":      return integer_type(i8, type_name)
	case "i16":     return integer_type(i16, type_name)
	case "i32":     return integer_type(i32, type_name)
	case "i64":     return integer_type(i64, type_name)
	case "i128":    return integer_type(i128, type_name)
	case "int":     return integer_type(int, type_name)
	case "u8":      return integer_type(u8, type_name)
	case "byte":    return integer_type(byte, type_name)
	case "u16":     return integer_type(u16, type_name)
	case "u32":     return integer_type(u32, type_name)
	case "u64":     return integer_type(u64, type_name)
	case "u128":    return integer_type(u128, type_name)
	case "uint":    return integer_type(uint, type_name)
	case "uintptr": return integer_type(uintptr, type_name)
	case "i16le":   return integer_type(i16le, type_name)
	case "i16be":   return integer_type(i16be, type_name)
	case "i32le":   return integer_type(i32le, type_name)
	case "i32be":   return integer_type(i32be, type_name)
	case "i64le":   return integer_type(i64le, type_name)
	case "i64be":   return integer_type(i64be, type_name)
	case "i128le":  return integer_type(i128le, type_name)
	case "i128be":  return integer_type(i128be, type_name)
	case "u16le":   return integer_type(u16le, type_name)
	case "u16be":   return integer_type(u16be, type_name)
	case "u32le":   return integer_type(u32le, type_name)
	case "u32be":   return integer_type(u32be, type_name)
	case "u64le":   return integer_type(u64le, type_name)
	case "u64be":   return integer_type(u64be, type_name)
	case "u128le":  return integer_type(u128le, type_name)
	case "u128be":  return integer_type(u128be, type_name)

	case "f16":     return float_type(f16, type_name, 11)
	case "f32":     return float_type(f32, type_name, 24)
	case "f64":     return float_type(f64, type_name, 53)
	case "f16le":   return float_type(f16le, type_name, 11)
	case "f16be":   return float_type(f16be, type_name, 11)
	case "f32le":   return float_type(f32le, type_name, 24)
	case "f32be":   return float_type(f32be, type_name, 24)
	case "f64le":   return float_type(f64le, type_name, 53)
	case "f64be":   return float_type(f64be, type_name, 53)

	case "bool":    return simple_type(bool, type_name, .Boolean)
	case "b8":      return simple_type(b8, type_name, .Boolean)
	case "b16":     return simple_type(b16, type_name, .Boolean)
	case "b32":     return simple_type(b32, type_name, .Boolean)
	case "b64":     return simple_type(b64, type_name, .Boolean)

	case "rune":    return simple_type(rune, type_name, .Rune)
	case "string":  return simple_type(string, type_name, .String)
	case "cstring": return simple_type(cstring, type_name, .C_String)

	case "skip":    return Element_Type{name = type_name, kind = .Skip}

	case "complex32", "complex64", "complex128", "quaternion64", "quaternion128", "quaternion256":
		hard_error(fmt.tprintf("%s isn't supported: complex numbers and quaternions have no standard text form to read from an input line", type_name))
	}

	// [N]u8 / [N]byte / [N]rune
	if strings.has_prefix(type_name, "[") {
		closing_bracket_index := strings.index_byte(type_name, ']')
		if closing_bracket_index < 0 do hard_error(fmt.tprintf("%q: an array type is written [N]u8, [N]byte or [N]rune", type_name))
		array_count, count_ok := strconv.parse_int(type_name[1:closing_bracket_index], 10)
		if !count_ok || array_count < 1 {
			hard_error(fmt.tprintf("%q: the array length must be a whole number of at least 1", type_name))
		}
		array_element_name := type_name[closing_bracket_index + 1:]
		switch array_element_name {
		case "u8", "byte":
			return Element_Type{name = type_name, kind = .Byte_Array, size = array_count, alignment = align_of(u8), array_count = array_count}
		case "rune":
			return Element_Type{name = type_name, kind = .Rune_Array, size = array_count * size_of(rune), alignment = align_of(rune), array_count = array_count}
		}
		hard_error(fmt.tprintf("%q: only [N]u8, [N]byte and [N]rune arrays hold text from an input line", type_name))
	}

	hard_error(fmt.tprintf("%q is not a type this tool knows - see cache_size_checker --help for the list", type_name))
}

@(private = "file")
integer_type :: proc($T: typeid, type_name: string) -> Element_Type where intrinsics.type_is_integer(T) {
	element_type := Element_Type{name = type_name, size = size_of(T), alignment = align_of(T)}
	when intrinsics.type_is_unsigned(T) {
		element_type.kind = .Unsigned_Integer
		element_type.maximum_unsigned = u128(max(T))
	} else {
		element_type.kind = .Signed_Integer
		element_type.minimum_signed = i128(min(T))
		element_type.maximum_signed = i128(max(T))
	}
	return element_type
}

@(private = "file")
float_type :: proc($T: typeid, type_name: string, mantissa_bits: int) -> Element_Type where intrinsics.type_is_float(T) {
	return Element_Type{name = type_name, kind = .Float, size = size_of(T), alignment = align_of(T), mantissa_bits = mantissa_bits}
}

@(private = "file")
simple_type :: proc($T: typeid, type_name: string, kind: Value_Kind) -> Element_Type {
	return Element_Type{name = type_name, kind = kind, size = size_of(T), alignment = align_of(T)}
}

// What was seen in one element position (one column) across all lines.
Column_Statistics :: struct {
	value_count:          int,
	// integers (signed and unsigned are both tracked as i128 where they fit;
	// an unsigned value above max(i128) sets has_huge_unsigned instead)
	minimum_integer:      i128,
	maximum_integer:      i128,
	has_huge_unsigned:    bool,
	maximum_unsigned:     u128,
	// floats
	minimum_float:        f64,
	maximum_float:        f64,
	all_floats_whole:     bool,
	// text
	maximum_text_bytes:   int,
	maximum_text_runes:   int,
	total_text_bytes:     int, // string / cstring: the text kept outside the array
	all_text_ascii:       bool,
}

column_statistics_init :: proc() -> Column_Statistics {
	return Column_Statistics {
		minimum_integer  = max(i128),
		maximum_integer  = min(i128),
		minimum_float    = math.F64_MAX,
		maximum_float    = -math.F64_MAX,
		all_floats_whole = true,
		all_text_ascii   = true,
	}
}

// Check that one input element fits in its type (a hard error if it doesn't)
// and add it to its column's statistics.
check_element :: proc(token: string, element_type: Element_Type, line_number, element_number: int, column_statistics: ^Column_Statistics) {
	where_it_is :: proc(token: string, element_type: Element_Type, line_number, element_number: int) -> string {
		return fmt.tprintf("line %d, element %d (%q) as %s", line_number, element_number, token, element_type.name)
	}

	column_statistics.value_count += 1
	switch element_type.kind {
	case .Skip:
		return

	case .Signed_Integer:
		value, parse_ok := parse_whole_number(token)
		if !parse_ok {
			hard_error(fmt.tprintf("%s: %s", where_it_is(token, element_type, line_number, element_number), not_a_whole_number_reason(token)))
		}
		if value < element_type.minimum_signed || value > element_type.maximum_signed {
			hard_error(fmt.tprintf("%s: %d doesn't fit - %s holds %d to %d",
				where_it_is(token, element_type, line_number, element_number), value, element_type.name,
				element_type.minimum_signed, element_type.maximum_signed))
		}
		column_statistics.minimum_integer = min(column_statistics.minimum_integer, value)
		column_statistics.maximum_integer = max(column_statistics.maximum_integer, value)

	case .Unsigned_Integer:
		if strings.has_prefix(token, "-") {
			if negative_value, negative_ok := parse_whole_number(token); negative_ok && negative_value == 0 {
				// "-0" is just 0
			} else {
				hard_error(fmt.tprintf("%s: a negative number doesn't fit - %s holds 0 to %d",
					where_it_is(token, element_type, line_number, element_number), element_type.name, element_type.maximum_unsigned))
			}
		}
		value, parse_ok := parse_unsigned_whole_number(strings.trim_prefix(token, "-"))
		if !parse_ok {
			hard_error(fmt.tprintf("%s: %s", where_it_is(token, element_type, line_number, element_number), not_a_whole_number_reason(token)))
		}
		if value > element_type.maximum_unsigned {
			hard_error(fmt.tprintf("%s: %d doesn't fit - %s holds 0 to %d",
				where_it_is(token, element_type, line_number, element_number), value, element_type.name, element_type.maximum_unsigned))
		}
		if value > u128(max(i128)) {
			column_statistics.has_huge_unsigned = true
			column_statistics.maximum_unsigned = max(column_statistics.maximum_unsigned, value)
		} else {
			column_statistics.minimum_integer = min(column_statistics.minimum_integer, i128(value))
			column_statistics.maximum_integer = max(column_statistics.maximum_integer, i128(value))
		}

	case .Float:
		value, parse_ok := strconv.parse_f64(token)
		if !parse_ok {
			hard_error(fmt.tprintf("%s: not a number", where_it_is(token, element_type, line_number, element_number)))
		}
		if math.is_inf(value) || math.is_nan(value) {
			hard_error(fmt.tprintf("%s: infinite or not-a-number values aren't input data", where_it_is(token, element_type, line_number, element_number)))
		}
		if !float_fits(value, element_type) {
			hard_error(fmt.tprintf("%s: %v is outside %s's range (largest: %v)",
				where_it_is(token, element_type, line_number, element_number), value, element_type.name, float_type_maximum(element_type)))
		}
		// A whole number must come out exact: 16777217 in an f32 would quietly become 16777216.
		if whole_value, is_whole := parse_whole_number(token); is_whole {
			if !whole_number_is_exact(whole_value, element_type.mantissa_bits) {
				hard_error(fmt.tprintf("%s: %d can't be stored exactly - %s holds every whole number only up to 2^%d (%d)",
					where_it_is(token, element_type, line_number, element_number), whole_value, element_type.name,
					element_type.mantissa_bits, i128(1) << uint(element_type.mantissa_bits)))
			}
		} else {
			column_statistics.all_floats_whole = false
		}
		column_statistics.minimum_float = min(column_statistics.minimum_float, value)
		column_statistics.maximum_float = max(column_statistics.maximum_float, value)

	case .Boolean:
		if _, parse_ok := strconv.parse_bool(token); !parse_ok {
			hard_error(fmt.tprintf("%s: not a boolean - write 1, 0, true, false, t or f", where_it_is(token, element_type, line_number, element_number)))
		}

	case .Rune:
		check_valid_utf8(token, element_type, line_number, element_number)
		rune_count := utf8.rune_count_in_string(token)
		if rune_count != 1 {
			hard_error(fmt.tprintf("%s: a rune holds exactly one character, this is %d characters", where_it_is(token, element_type, line_number, element_number), rune_count))
		}
		add_text_statistics(token, column_statistics)

	case .String, .C_String:
		check_valid_utf8(token, element_type, line_number, element_number)
		add_text_statistics(token, column_statistics)
		column_statistics.total_text_bytes += len(token) + (1 if element_type.kind == .C_String else 0) // (cstring: its 0 byte)

	case .Byte_Array:
		if len(token) > element_type.array_count {
			hard_error(fmt.tprintf("%s: %d bytes don't fit - %s holds at most %d", where_it_is(token, element_type, line_number, element_number),
				len(token), element_type.name, element_type.array_count))
		}
		add_text_statistics(token, column_statistics)

	case .Rune_Array:
		check_valid_utf8(token, element_type, line_number, element_number)
		rune_count := utf8.rune_count_in_string(token)
		if rune_count > element_type.array_count {
			hard_error(fmt.tprintf("%s: %d characters don't fit - %s holds at most %d", where_it_is(token, element_type, line_number, element_number),
				rune_count, element_type.name, element_type.array_count))
		}
		add_text_statistics(token, column_statistics)
	}
}

// Plain decimal numbers of up to 18 digits (any value an i64 holds, nearly)
// are parsed with 64-bit arithmetic: strconv.parse_i128 divides 128-bit
// numbers for every digit, which CPUs can't do in one instruction - ~70x
// slower on a million-line input. Anything else (0x / 0b / 0o prefixes,
// underscores, longer numbers) goes to strconv.
FAST_PARSE_MAXIMUM_DIGITS :: 18

parse_whole_number :: proc(token: string) -> (value: i128, ok: bool) {
	digits := token
	is_negative := false
	if len(digits) > 1 && (digits[0] == '-' || digits[0] == '+') {
		is_negative = digits[0] == '-'
		digits = digits[1:]
	}
	if fast_value, fast_ok := parse_short_decimal(digits); fast_ok {
		return -i128(fast_value) if is_negative else i128(fast_value), true
	}
	return strconv.parse_i128(token)
}

parse_unsigned_whole_number :: proc(token: string) -> (value: u128, ok: bool) {
	digits := strings.trim_prefix(token, "+")
	if fast_value, fast_ok := parse_short_decimal(digits); fast_ok do return u128(fast_value), true
	return strconv.parse_u128(token)
}

// Only digits, 1 to FAST_PARSE_MAXIMUM_DIGITS of them: the value. Anything
// else: not ok (the caller falls back to strconv).
@(private = "file")
parse_short_decimal :: proc(digits: string) -> (value: u64, ok: bool) {
	if len(digits) == 0 || len(digits) > FAST_PARSE_MAXIMUM_DIGITS do return 0, false
	for byte_index in 0 ..< len(digits) {
		digit := digits[byte_index]
		if digit < '0' || digit > '9' do return 0, false
		value = value * 10 + u64(digit - '0')
	}
	return value, true
}

@(private = "file")
not_a_whole_number_reason :: proc(token: string) -> string {
	digits := strings.trim_left(token, "+-")
	looks_like_digits := len(digits) > 0
	for character in digits do if character < '0' || character > '9' do looks_like_digits = false
	return "too large even for a 128-bit integer" if looks_like_digits else "not a whole number"
}

@(private = "file")
check_valid_utf8 :: proc(token: string, element_type: Element_Type, line_number, element_number: int) {
	if !utf8.valid_string(token) {
		hard_error(fmt.tprintf("line %d, element %d as %s: not valid UTF-8 text", line_number, element_number, element_type.name))
	}
}

@(private = "file")
add_text_statistics :: proc(token: string, column_statistics: ^Column_Statistics) {
	column_statistics.maximum_text_bytes = max(column_statistics.maximum_text_bytes, len(token))
	column_statistics.maximum_text_runes = max(column_statistics.maximum_text_runes, utf8.rune_count_in_string(token))
	for byte_index in 0 ..< len(token) do if token[byte_index] >= 0x80 do column_statistics.all_text_ascii = false
}

// Does a (finite) value stay finite once converted to this float type?
@(private = "file")
float_fits :: proc(value: f64, element_type: Element_Type) -> bool {
	switch element_type.mantissa_bits {
	case 11: return !math.is_inf(f64(f16(value)))
	case 24: return !math.is_inf(f64(f32(value)))
	}
	return true
}

@(private = "file")
float_type_maximum :: proc(element_type: Element_Type) -> f64 {
	switch element_type.mantissa_bits {
	case 11: return f64(math.F16_MAX)
	case 24: return f64(math.F32_MAX)
	}
	return math.F64_MAX
}

// A whole number is exact in a float with this many mantissa bits if, with
// its trailing zero bits removed, what is left fits in the mantissa.
@(private = "file")
whole_number_is_exact :: proc(whole_value: i128, mantissa_bits: int) -> bool {
	magnitude := u128(whole_value) if whole_value >= 0 else u128(-(whole_value + 1)) + 1
	if magnitude == 0 do return true
	for magnitude & 1 == 0 do magnitude >>= 1
	return magnitude < u128(1) << uint(mantissa_bits)
}

// The smallest types that hold everything seen in a column (for the report).
smallest_fitting_types :: proc(element_type: Element_Type, column_statistics: Column_Statistics) -> string {
	if column_statistics.value_count == 0 do return "-"
	switch element_type.kind {
	case .Skip:
		return "-"
	case .Signed_Integer, .Unsigned_Integer:
		if column_statistics.has_huge_unsigned do return "u128"
		minimum, maximum := column_statistics.minimum_integer, column_statistics.maximum_integer
		smallest_signed := "i128"
		if minimum >= i128(min(i64)) && maximum <= i128(max(i64)) do smallest_signed = "i64"
		if minimum >= i128(min(i32)) && maximum <= i128(max(i32)) do smallest_signed = "i32"
		if minimum >= i128(min(i16)) && maximum <= i128(max(i16)) do smallest_signed = "i16"
		if minimum >= i128(min(i8))  && maximum <= i128(max(i8))  do smallest_signed = "i8"
		if minimum < 0 do return smallest_signed
		smallest_unsigned := "u128"
		if maximum <= i128(max(u64)) do smallest_unsigned = "u64"
		if maximum <= i128(max(u32)) do smallest_unsigned = "u32"
		if maximum <= i128(max(u16)) do smallest_unsigned = "u16"
		if maximum <= i128(max(u8))  do smallest_unsigned = "u8"
		return fmt.tprintf("%s (signed: %s)", smallest_unsigned, smallest_signed)
	case .Float:
		if column_statistics.all_floats_whole do return "all whole numbers - an integer type may fit"
		return "-"
	case .Boolean:
		return "bool or b8 (1 byte)"
	case .Rune, .String, .C_String, .Byte_Array, .Rune_Array:
		if column_statistics.all_text_ascii {
			return fmt.tprintf("[%d]u8 (all ASCII)", max(column_statistics.maximum_text_bytes, 1))
		}
		return fmt.tprintf("[%d]u8 or [%d]rune", max(column_statistics.maximum_text_bytes, 1), max(column_statistics.maximum_text_runes, 1))
	}
	return "-"
}

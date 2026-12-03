package cache_size_checker

/*
    HARD ERRORS: anything unexpected - a value that doesn't fit its type, a
    line with the wrong number of elements, a bad option - prints its message
    on stderr and stops with exit code 3. Never a warning that carries on: a
    size worked out from data that didn't really fit would be wrong.
*/

import "core:fmt"
import "core:os"

hard_error :: proc(message: string) -> ! {
	fmt.eprintfln("\nHARD ERROR: %s", message)
	os.exit(3)
}

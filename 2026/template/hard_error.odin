package main

/*
    HARD ERRORS: the rule for this command-line tool.

    Anything unexpected - a bad setting, a missing file, a full pool, a bad
    argument - is a HARD ERROR: the message on stderr, then the program stops
    with exit code 3. Never a warning that carries on, never a silent
    fallback or clamp: those sweep a problem under the rug, and an answer
    from a run that went wrong is worse than no answer.
*/

import "core:fmt"
import "core:os"

hard_error :: proc(message: string) -> ! {
	fmt.eprintfln("\nHARD ERROR: %s", message)
	os.exit(3)
}

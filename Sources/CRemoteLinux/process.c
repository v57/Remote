// Process set-up that Swift can't express under strict concurrency (glibc's stdout is a mutable global).
#ifdef __linux__
#include "CRemoteLinux.h"
#include <stdio.h>

void rl_line_buffer_stdout(void) { setvbuf(stdout, NULL, _IOLBF, 0); }
#endif

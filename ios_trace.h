#pragma once

// Traces can include command arguments and captured output. Require an
// explicit opt-in even in development builds.
#if DEBUG && defined(IOS_SYSTEM_TRACE_COMMANDS) && IOS_SYSTEM_TRACE_COMMANDS
#define IOS_TRACE(...) NSLog(__VA_ARGS__)
#else
#define IOS_TRACE(...) ((void)0)
#endif

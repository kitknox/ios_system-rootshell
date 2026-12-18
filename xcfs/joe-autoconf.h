/* autoconf.h - iOS/macOS configuration for Joe's Own Editor */
/* Generated for ios_system framework integration */

#ifndef JOE_AUTOCONF_H
#define JOE_AUTOCONF_H

/* Package information */
#define PACKAGE "joe"
#define PACKAGE_NAME "joe"
#define PACKAGE_STRING "joe 4.6"
#define PACKAGE_VERSION "4.6"
#define VERSION "4.6"

/* System paths - these will be overridden at runtime for iOS */
#define JOERC "/etc/joe"
#define JOEDATA "/usr/share/joe"

/* Terminal capabilities */
#define TERMINFO 1
#define HAVE_CURSES_H 1
#define HAVE_TERM_H 1

/* POSIX terminal I/O */
#define HAVE_POSIX_TERMIOS 1

/* Signal handler return type (always void on modern systems) */
#define RETSIGTYPE void

/* ANSI C prototypes */
#define PARAMS(x) x

/* Thread-local storage for ios_system thread safety */
#define JOE_TLS __thread

/* iOS build flag for platform-specific code */
#ifdef __APPLE__
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE || TARGET_OS_SIMULATOR || TARGET_OS_MACCATALYST || TARGET_OS_VISION
#define JOE_IOS_BUILD 1
#endif
#endif

/* snprintf is available */
#define HAVE_SNPRINTF 1

/* Standard headers */
#define HAVE_DIRENT_H 1
#define HAVE_FCNTL_H 1
#define HAVE_LIMITS_H 1
#define HAVE_LOCALE_H 1
#define HAVE_MEMORY_H 1
#define HAVE_PWD_H 1
#define HAVE_SIGNAL_H 1
#define HAVE_STDARG_H 1
#define HAVE_STDDEF_H 1
#define HAVE_STDINT_H 1
#define HAVE_STDLIB_H 1
#define HAVE_STRING_H 1
#define HAVE_STRINGS_H 1
#define HAVE_SYS_IOCTL_H 1
#define HAVE_SYS_PARAM_H 1
#define HAVE_SYS_STAT_H 1
#define HAVE_SYS_TIME_H 1
#define HAVE_SYS_TYPES_H 1
#define HAVE_SYS_WAIT_H 1
#define HAVE_TERMIOS_H 1
#define HAVE_TIME_H 1
#define HAVE_UNISTD_H 1
#define HAVE_UTIME_H 1
#define HAVE_WCHAR_H 1

/* Functions */
#define HAVE_FORK 1
#define HAVE_GETCWD 1
#define HAVE_GETENV 1
#define HAVE_ISATTY 1
#define HAVE_MKDIR 1
#define HAVE_MKSTEMP 1
#define HAVE_PUTENV 1
#define HAVE_SETENV 1
#define HAVE_SETITIMER 1
#define HAVE_SETLOCALE 1
#define HAVE_SIGACTION 1
#define HAVE_SNPRINTF 1
#define HAVE_STAT 1
#define HAVE_STRCHR 1
#define HAVE_STRDUP 1
#define HAVE_STRERROR 1
#define HAVE_STRSTR 1
#define HAVE_UTIME 1

/* Math functions */
#define HAVE_SIN 1
#define HAVE_COS 1
#define HAVE_TAN 1
#define HAVE_EXP 1
#define HAVE_SQRT 1
#define HAVE_CBRT 1
#define HAVE_LOG 1
#define HAVE_LOG10 1
#define HAVE_ASIN 1
#define HAVE_ACOS 1
#define HAVE_ATAN 1
#define HAVE_SINH 1
#define HAVE_COSH 1
#define HAVE_TANH 1
#define HAVE_ASINH 1
#define HAVE_ACOSH 1
#define HAVE_ATANH 1
#define HAVE_FLOOR 1
#define HAVE_CEIL 1
#define HAVE_FABS 1
#define HAVE_ERF 1
#define HAVE_ERFC 1
#define HAVE_HYPOT 1
#define HAVE_J0 1
#define HAVE_J1 1
#define HAVE_Y0 1
#define HAVE_Y1 1

/* BSD/Apple-specific */
#define SETPGRP_VOID 1

#ifdef __APPLE__
#include <TargetConditionals.h>
#if TARGET_OS_OSX && !TARGET_OS_MACCATALYST
/* macOS only - these don't exist on iOS/visionOS/Catalyst */
#define HAVE_OPENPTY 1
#define HAVE_LOGIN_TTY 1
#define HAVE_LIBUTIL_H 1
#define HAVE_UTMP_H 1
#endif
/* HAVE_PTY_H is NOT defined - macOS uses <util.h> instead */
#define GWINSZ_IN_SYS_IOCTL 1
#endif

/* Types */
#define SIZEOF_CHAR 1
#define SIZEOF_SHORT 2
#define SIZEOF_INT 4
#define SIZEOF_LONG 8
#define SIZEOF_LONG_LONG 8
#define SIZEOF_VOID_P 8
#define SIZEOF_OFF_T 8

/* Enable features */
#define HAVE_WCWIDTH 1

/* Spell checker - disabled on iOS */
#define SPELL ""

/* sighandler_t is a GNU extension - define it for Apple platforms */
#ifdef __APPLE__
#ifndef HAVE_SIGHANDLER_T
typedef void (*sighandler_t)(int);
#endif
#endif

#endif /* JOE_AUTOCONF_H */

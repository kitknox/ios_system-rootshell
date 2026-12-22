//
//  libc_replacement.c
//  ios_system
//
//  Created by Nicolas Holzschuch on 30/04/2018.
//  Copyright © 2018 Nicolas Holzschuch. All rights reserved.
//
#include <stdlib.h>
#include <stdio.h>
#include <wchar.h>
#include <unistd.h>
#include <errno.h>
#include <string.h>
#include <limits.h>
#include <fcntl.h>
#include <sys/wait.h>
#include <sys/param.h>
#include <sys/select.h>
#include <time.h>
#include <poll.h>
#include <dlfcn.h>  // for dlopen()/dlsym()/dlclose()

#include "ios_error.h"
#include "ios_env_manager.h"
#undef open
#undef fopen
#undef close
#undef fclose
#undef write
#undef read
#undef select
#undef pselect
#undef poll
#undef sleep
#undef usleep
#undef nanosleep
#undef fwrite
#undef fread
#undef getc
#undef getline
#undef getdelim
#undef fgetwln
#undef fgetln
#undef fgetc
#undef fgets
#undef puts
#undef fputs
#undef fputc
#undef putw
#undef putp
#undef fflush
#undef getenv
#undef setenv
#undef unsetenv

// in order to run webAssembly commands sequentially, we first stack them, then run them in command line order:
// At this point, this could just be a mutex.

int preparingWebAssemblyCommands = 0;
int orderOfWebAssemblyCommands = 0;
void startedPreparingWebAssemblyCommand(void) {
    preparingWebAssemblyCommands += 1;
    orderOfWebAssemblyCommands += 1;
}

int webAssemblyCommandOrder(void) {
    return orderOfWebAssemblyCommands;
}

void finishedPreparingWebAssemblyCommand(void) {
    if (preparingWebAssemblyCommands > 0)
        preparingWebAssemblyCommands -= 1;
}

static void executeWebAssemblyCommandsInOrder(void) {
    void (*function)(void) = NULL;
    function = dlsym(RTLD_MAIN_ONLY, "executeWebAssemblyCommands");
    if (function == NULL) {
        // more extensive search, but more expensive too.
        function = dlsym(RTLD_DEFAULT, "executeWebAssemblyCommands");
    }
    if (function != NULL) {
        while (preparingWebAssemblyCommands > 0) {
            // Empty loops create problems in Release mode.
            if (thread_stdout != NULL) { fflush(thread_stdout); }
            if (thread_stderr != NULL) { fflush(thread_stderr); }
        }
        function();
    }
    orderOfWebAssemblyCommands = 0;
}

// Descriptor waits do not depend on cwd. Reacquire ownership before any
// command code runs again, including on timeout, errors, or cancellation.
static int resume_after_wait(bool suspended, int result, int error) {
    if (suspended) {
        int resumed = ios_command_resume_cwd();
        if (resumed) { errno = resumed == ECANCELED ? EINTR : resumed; return -1; }
    }
    errno = error;
    return result;
}

static int wait_poll(struct pollfd *fds, nfds_t count, int timeout) {
    if (timeout != 0) {
        int ready = poll(fds, count, 0);
        if (ready != 0) return ready;
    }
    bool suspended = timeout != 0 && ios_command_suspend_cwd();
    int result = poll(fds, count, timeout);
    return resume_after_wait(suspended, result, errno);
}

static int ios_wait_for_cancel_or_timeout_ms(int timeout_ms) {
    if (ios_sessionCancelRequested()) {
        errno = EINTR;
        return -1;
    }

    int cancel_fd = ios_sessionCancelFD();
    if (cancel_fd < 0) {
        return wait_poll(NULL, 0, timeout_ms);
    }

    struct pollfd cancel_pollfd;
    cancel_pollfd.fd = cancel_fd;
    cancel_pollfd.events = POLLIN | POLLERR | POLLHUP;
    cancel_pollfd.revents = 0;

    int result = wait_poll(&cancel_pollfd, 1, timeout_ms);
    if (result <= 0) {
        return result;
    }

    errno = EINTR;
    return -1;
}

static struct timespec ios_timespec_subtract(struct timespec lhs, struct timespec rhs) {
    lhs.tv_sec -= rhs.tv_sec;
    lhs.tv_nsec -= rhs.tv_nsec;
    if (lhs.tv_nsec < 0) {
        lhs.tv_sec -= 1;
        lhs.tv_nsec += 1000000000L;
    }
    if (lhs.tv_sec < 0) {
        lhs.tv_sec = 0;
        lhs.tv_nsec = 0;
    }
    return lhs;
}

static int ios_timespec_is_zero(struct timespec value) {
    return value.tv_sec == 0 && value.tv_nsec == 0;
}

static int ios_nanosleep_internal(const struct timespec *rqtp, struct timespec *rmtp) {
    if (rqtp == NULL || rqtp->tv_sec < 0 || rqtp->tv_nsec < 0 || rqtp->tv_nsec >= 1000000000L) {
        errno = EINVAL;
        return -1;
    }

    struct timespec remaining = *rqtp;
    while (!ios_timespec_is_zero(remaining)) {
        struct timespec before;
        struct timespec after;
        int timeout_ms;

        if (clock_gettime(CLOCK_MONOTONIC, &before) != 0) {
            if (rmtp != NULL) {
                *rmtp = remaining;
            }
            return -1;
        }

        if (remaining.tv_sec > (INT_MAX / 1000)) {
            timeout_ms = INT_MAX;
        } else {
            long long timeout_ms_ll = (long long)remaining.tv_sec * 1000LL +
                (long long)((remaining.tv_nsec + 999999L) / 1000000L);
            timeout_ms = (timeout_ms_ll <= 0) ? 1 : (int)timeout_ms_ll;
        }

        if (ios_wait_for_cancel_or_timeout_ms(timeout_ms) < 0) {
            if (clock_gettime(CLOCK_MONOTONIC, &after) == 0) {
                remaining = ios_timespec_subtract(remaining, ios_timespec_subtract(after, before));
            }
            if (rmtp != NULL) {
                *rmtp = remaining;
            }
            return -1;
        }

        if (clock_gettime(CLOCK_MONOTONIC, &after) != 0) {
            remaining.tv_sec = 0;
            remaining.tv_nsec = 0;
            break;
        }
        remaining = ios_timespec_subtract(remaining, ios_timespec_subtract(after, before));
    }

    if (rmtp != NULL) {
        rmtp->tv_sec = 0;
        rmtp->tv_nsec = 0;
    }
    return 0;
}

static int ios_wait_for_fd_or_cancel(int fd, short events, int timeout_ms) {
    if (fd < 0) {
        errno = EBADF;
        return -1;
    }
    if (ios_sessionCancelRequested()) {
        errno = EINTR;
        return -1;
    }

    int cancel_fd = ios_sessionCancelFD();
    if (cancel_fd < 0 || cancel_fd == fd) {
        return 0;
    }

    struct pollfd fds[2];
    fds[0].fd = fd;
    fds[0].events = events | POLLERR | POLLHUP;
    fds[0].revents = 0;
    fds[1].fd = cancel_fd;
    fds[1].events = POLLIN | POLLERR | POLLHUP;
    fds[1].revents = 0;

    for (;;) {
        int result = wait_poll(fds, 2, timeout_ms);
        if (result < 0) {
            if (errno == EINTR && !ios_sessionCancelRequested()) {
                continue;
            }
            return -1;
        }
        if (result == 0) {
            return 0;
        }
        if (fds[1].revents != 0) {
            errno = EINTR;
            return -1;
        }
        if (fds[0].revents & POLLNVAL) {
            // Darwin cannot poll some valid character devices, including
            // /dev/null. Let their native read determine EOF or an error.
            if (fcntl(fd, F_GETFD) >= 0) return 0;
            errno = EBADF;
            return -1;
        }
        return 0;
    }
}

unsigned int ios_sleep(unsigned int seconds) {
    struct timespec request;
    struct timespec remaining;

    request.tv_sec = seconds;
    request.tv_nsec = 0;
    if (ios_nanosleep_internal(&request, &remaining) == 0) {
        return 0;
    }
    return (unsigned int)(remaining.tv_sec + (remaining.tv_nsec != 0 ? 1 : 0));
}

int ios_usleep(useconds_t usec) {
    struct timespec request;

    request.tv_sec = usec / 1000000U;
    request.tv_nsec = (long)(usec % 1000000U) * 1000L;
    return ios_nanosleep_internal(&request, NULL);
}

int ios_nanosleep(const struct timespec *rqtp, struct timespec *rmtp) {
    return ios_nanosleep_internal(rqtp, rmtp);
}

// Darwin/BSD stdio exposes buffered byte count and buffer pointer in FILE.
// These fields are not portable and this helper is intentionally platform-specific.
static size_t ios_stream_buffered_input(FILE *stream) {
    return (stream != NULL && stream->_r > 0) ? (size_t)stream->_r : 0;
}

// funopen streams have no pollable descriptor. Let their callbacks wait.
static int wait_for_stream_input(FILE *stream) {
    if (ios_sessionCancelRequested()) {
        errno = EINTR;
        return -1;
    }
    int fd = fileno(stream);
    return fd < 0 ? 0 : ios_wait_for_fd_or_cancel(fd, POLLIN, -1);
}

static bool ios_should_abort_stdio_write(FILE *stream) {
    if (!ios_sessionCancelRequested() || stream == NULL) {
        return false;
    }

    if (thread_stdout != NULL && fileno(stream) == fileno(thread_stdout)) {
        errno = EINTR;
        return true;
    }
    if (fileno(stream) == STDOUT_FILENO) {
        errno = EINTR;
        return true;
    }
    return false;
}


int printf (const char *format, ...) {
    va_list arg;
    int done;
    
    va_start (arg, format);
    if (ios_sessionCancelRequested()) {
        errno = EINTR;
        va_end(arg);
        return -1;
    }
    done = vfprintf (thread_stdout ?: stdout, format, arg);
    va_end (arg);
    
    return done;
}

// #define debugPrint
int fprintf(FILE * restrict stream, const char * restrict format, ...) {
    va_list arg;
    int done;
    if (thread_stderr == NULL) thread_stderr = stderr;
    if (thread_stdout == NULL) thread_stdout = stdout;

    va_start (arg, format);
    if (stream != NULL && ios_should_abort_stdio_write(stream)) {
        va_end(arg);
        return -1;
    }
    if (fileno(stream) == STDOUT_FILENO) done = vfprintf (thread_stdout, format, arg);
#ifndef debugPrint
    else if (fileno(stream) == STDERR_FILENO) done = vfprintf (thread_stderr, format, arg);
    // iOS, debug:
#else
    else if ((fileno(stream) == STDERR_FILENO) || (fileno(stream) == fileno(thread_stderr))) done = vfprintf (stderr, format, arg);
#endif
    else done = vfprintf (stream, format, arg);
    va_end (arg);
    
    return done;
}
int scanf (const char *format, ...) {
    int             count;
    va_list ap;
    
    if (thread_stderr == NULL) thread_stderr = stderr;
    if (thread_stdout == NULL) thread_stdout = stdout;
    if (thread_stdin == NULL) thread_stdin = stdin;

    fflush(thread_stdout);
    fflush(thread_stderr);
    if (thread_stdin != NULL && wait_for_stream_input(thread_stdin) < 0) {
        return EOF;
    }
    va_start (ap, format);
    count = vfscanf (thread_stdin, format, ap);
    va_end (ap);
    return (count);
}
int ios_fflush(FILE *stream) {
    if (stream == NULL) return 0;
    if (thread_stdout == NULL) thread_stdout = stdout;
    if (thread_stderr == NULL) thread_stderr = stderr;

    if (fileno(stream) == STDOUT_FILENO) return fflush(thread_stdout);
    if (fileno(stream) == STDERR_FILENO) return fflush(thread_stderr);
    return fflush(stream);
}
ssize_t ios_write(int fildes, const void *buf, size_t nbyte) {
    if (ios_sessionCancelRequested() && (fildes == STDOUT_FILENO || (thread_stdout != NULL && fildes == fileno(thread_stdout)))) {
        errno = EINTR;
        return -1;
    }
    if (thread_stdout == NULL) thread_stdout = stdout;
    if (thread_stderr == NULL) thread_stderr = stderr;
    if (fildes == STDOUT_FILENO) return write(fileno(thread_stdout), buf, nbyte);
    if (fildes == STDERR_FILENO) return write(fileno(thread_stderr), buf, nbyte);
    return write(fildes, buf, nbyte);
}

ssize_t ios_read(int fildes, void *buf, size_t nbyte) {
    if (thread_stdin == NULL) thread_stdin = stdin;

    int effective_fd = fildes;
    if (fildes == STDIN_FILENO && thread_stdin != NULL) {
        effective_fd = fileno(thread_stdin);
    }

    if (ios_sessionCancelRequested()) {
        errno = EINTR;
        return -1;
    }

    int flags = fcntl(effective_fd, F_GETFL, 0);
    bool is_nonblocking = (flags >= 0) && ((flags & O_NONBLOCK) != 0);
    if (!is_nonblocking && ios_wait_for_fd_or_cancel(effective_fd, POLLIN, -1) < 0) {
        return -1;
    }

    for (;;) {
        ssize_t result = read(effective_fd, buf, nbyte);
        if (result < 0 && errno == EINTR && !ios_sessionCancelRequested()) {
            if (!is_nonblocking && ios_wait_for_fd_or_cancel(effective_fd, POLLIN, -1) < 0) {
                return -1;
            }
            continue;
        }
        return result;
    }
}

int ios_select(int nfds, fd_set *restrict readfds, fd_set *restrict writefds, fd_set *restrict errorfds, struct timeval *restrict timeout) {
    if (ios_sessionCancelRequested()) {
        errno = EINTR;
        return -1;
    }

    int cancel_fd = ios_sessionCancelFD();
    if (cancel_fd < 0 || cancel_fd >= FD_SETSIZE) {
        return select(nfds, readfds, writefds, errorfds, timeout);
    }

    bool caller_watched_cancel_fd = (readfds != NULL) && FD_ISSET(cancel_fd, readfds);
    fd_set local_readfds;
    if (readfds != NULL) {
        local_readfds = *readfds;
    } else {
        FD_ZERO(&local_readfds);
    }
    FD_SET(cancel_fd, &local_readfds);

    int effective_nfds = (cancel_fd >= nfds) ? cancel_fd + 1 : nfds;
    bool suspended = (!timeout || timeout->tv_sec || timeout->tv_usec) && ios_command_suspend_cwd();
    int result = select(effective_nfds, &local_readfds, writefds, errorfds, timeout);
    result = resume_after_wait(suspended, result, errno);
    if (result < 0) return result;

    if (FD_ISSET(cancel_fd, &local_readfds)) {
        errno = EINTR;
        return -1;
    }

    if (readfds != NULL) {
        if (!caller_watched_cancel_fd) {
            FD_CLR(cancel_fd, &local_readfds);
        }
        *readfds = local_readfds;
    }
    return result;
}

int ios_pselect(int nfds, fd_set *restrict readfds, fd_set *restrict writefds, fd_set *restrict errorfds, const struct timespec *restrict timeout, const sigset_t *restrict sigmask) {
    if (ios_sessionCancelRequested()) {
        errno = EINTR;
        return -1;
    }

    int cancel_fd = ios_sessionCancelFD();
    if (cancel_fd < 0 || cancel_fd >= FD_SETSIZE) {
        return pselect(nfds, readfds, writefds, errorfds, timeout, sigmask);
    }

    bool caller_watched_cancel_fd = (readfds != NULL) && FD_ISSET(cancel_fd, readfds);
    fd_set local_readfds;
    if (readfds != NULL) {
        local_readfds = *readfds;
    } else {
        FD_ZERO(&local_readfds);
    }
    FD_SET(cancel_fd, &local_readfds);

    int effective_nfds = (cancel_fd >= nfds) ? cancel_fd + 1 : nfds;
    bool suspended = (!timeout || timeout->tv_sec || timeout->tv_nsec) && ios_command_suspend_cwd();
    int result = pselect(effective_nfds, &local_readfds, writefds, errorfds, timeout, sigmask);
    result = resume_after_wait(suspended, result, errno);
    if (result < 0) return result;

    if (FD_ISSET(cancel_fd, &local_readfds)) {
        errno = EINTR;
        return -1;
    }

    if (readfds != NULL) {
        if (!caller_watched_cancel_fd) {
            FD_CLR(cancel_fd, &local_readfds);
        }
        *readfds = local_readfds;
    }
    return result;
}

int ios_poll(struct pollfd fds[], nfds_t nfds, int timeout) {
    if (ios_sessionCancelRequested()) {
        errno = EINTR;
        return -1;
    }

    int cancel_fd = ios_sessionCancelFD();
    if (cancel_fd < 0) {
        return wait_poll(fds, nfds, timeout);
    }

    struct pollfd stack_fds[65];
    struct pollfd *local_fds = stack_fds;
    size_t needed_fds = (size_t)nfds + 1;
    bool heap_allocated = false;

    if (needed_fds > (sizeof(stack_fds) / sizeof(stack_fds[0]))) {
        if (needed_fds > (SIZE_MAX / sizeof(struct pollfd))) {
            errno = ENOMEM;
            return -1;
        }
        local_fds = malloc(needed_fds * sizeof(struct pollfd));
        if (local_fds == NULL) {
            errno = ENOMEM;
            return -1;
        }
        heap_allocated = true;
    }

    for (nfds_t i = 0; i < nfds; i++) {
        local_fds[i] = fds[i];
        local_fds[i].revents = 0;
    }
    local_fds[nfds].fd = cancel_fd;
    local_fds[nfds].events = POLLIN | POLLERR | POLLHUP;
    local_fds[nfds].revents = 0;

    int result = wait_poll(local_fds, nfds + 1, timeout);
    if (result < 0) {
        if (heap_allocated) {
            free(local_fds);
        }
        return result;
    }

    if (local_fds[nfds].revents != 0) {
        errno = EINTR;
        if (heap_allocated) {
            free(local_fds);
        }
        return -1;
    }

    for (nfds_t i = 0; i < nfds; i++) {
        fds[i].revents = local_fds[i].revents;
    }
    if (heap_allocated) {
        free(local_fds);
    }
    return result;
}

size_t ios_fwrite(const void *restrict ptr, size_t size, size_t nitems, FILE *restrict stream) {
#ifdef debugPrint
    return fwrite(ptr, size, nitems, stderr);
#endif
    if (stream != NULL && ios_should_abort_stdio_write(stream)) {
        return 0;
    }
    if (thread_stdout == NULL) thread_stdout = stdout;
    if (thread_stderr == NULL) thread_stderr = stderr;
    if (fileno(stream) == STDOUT_FILENO) return fwrite(ptr, size, nitems, thread_stdout);
    if (fileno(stream) == STDERR_FILENO) return fwrite(ptr, size, nitems, thread_stderr);
    return fwrite(ptr, size, nitems, stream);
}

// Darwin exposes the stdio error flag alongside the buffer fields used above.
// Allocation failures must remain distinguishable from clean EOF for callers
// such as sed's in-place editor, which discards its temporary output on error.
static int stream_error(FILE *stream, int error) {
    flockfile(stream);
    stream->_flags |= __SERR;
    funlockfile(stream);
    errno = error;
    return -1;
}

size_t ios_fread(void *restrict ptr, size_t size, size_t nitems, FILE *restrict stream) {
    if (!stream) { errno = EINVAL; return 0; }
    if (!size || !nitems) return 0;
    if (nitems > SIZE_MAX / size) { errno = EOVERFLOW; return 0; }
    size_t requested = size * nitems, length = 0;
    unsigned char *out = ptr;
    while (length < requested) {
        if (ios_sessionCancelRequested()) { stream_error(stream, EINTR); break; }
        if (feof(stream) || ferror(stream)) break;
        size_t available = ios_stream_buffered_input(stream);
        if (available) {
            size_t count = requested - length < available ? requested - length : available;
            size_t got = fread(out + length, 1, count, stream);
            length += got;
            if (got != count) break;
        } else if ((stream->_flags & (__SNBF | __SRD)) == (__SNBF | __SRD) && fileno(stream) >= 0) {
            // fread on an unbuffered FILE may itself issue one-byte reads.
            // Read a bounded block after readiness, retaining stdio's EOF,
            // error and offset semantics without waiting to fill the block.
            if (wait_for_stream_input(stream) < 0) { stream_error(stream, errno); break; }
            size_t count = requested - length;
            if (count > 65536) count = 65536;
            flockfile(stream);
            ssize_t got = read(fileno(stream), out + length, count);
            int error = errno;
            stream->_flags &= ~__SOFF;
            if (!got) stream->_flags |= __SEOF;
            if (got < 0 && error != EINTR) stream->_flags |= __SERR;
            funlockfile(stream);
            errno = error;
            if (got < 0 && error == EINTR) continue;
            if (got <= 0) break;
            length += (size_t)got;
        } else {
            int ch = ios_fgetc(stream);
            if (ch == EOF) break;
            out[length++] = ch;
        }
    }
    return length / size;
}

int ios_fgetc(FILE *stream) {
    if (stream == NULL) {
        errno = EINVAL;
        return EOF;
    }
    if (ios_sessionCancelRequested()) {
        stream_error(stream, EINTR);
        return EOF;
    }
    if (feof(stream) || ferror(stream)) return EOF;
    if (ios_stream_buffered_input(stream) == 0 &&
        wait_for_stream_input(stream) < 0) {
        stream_error(stream, errno);
        return EOF;
    }
    return fgetc(stream);
}

char *ios_fgets(char *restrict s, int size, FILE *restrict stream) {
    if (!s || !stream || size <= 0) { errno = EINVAL; return NULL; }
    int count = 0;
    while (count < size - 1) {
        int ch = ios_fgetc(stream);
        if (ch == EOF) {
            if (!count || ios_sessionCancelRequested()) return NULL;
            break;
        }
        s[count++] = ch;
        if (ch == '\n') break;
    }
    s[count] = 0;
    return s;
}


ssize_t ios_getdelim(char **line, size_t *capacity, int delimiter, FILE *stream) {
    if (!line || !capacity || !stream) { errno = EINVAL; return -1; }
    if (!*line || !*capacity) {
        char *initial = realloc(*line, 128);
        if (!initial) return stream_error(stream, ENOMEM);
        *line = initial;
        *capacity = 128;
    }
    size_t length = 0;
    for (;;) {
        int ch = ios_fgetc(stream);
        if (ch == EOF) {
            if (!length || ios_sessionCancelRequested() || ferror(stream)) return -1;
            break;
        }
        // Copy the already buffered portion in one operation. Never ask libc
        // to fetch another buffer without polling for cancellation first.
        size_t available = ios_stream_buffered_input(stream);
        char *end = available ? memchr(stream->_p, delimiter, available) : NULL;
        size_t extra = ch == (unsigned char)delimiter ? 0 : end ? (size_t)(end - (char *)stream->_p) + 1 : available;
        if (length > (size_t)SSIZE_MAX - extra - 2) { return stream_error(stream, EOVERFLOW); }
        size_t needed = length + extra + 2;
        if (!*line || *capacity < needed) {
            size_t grown = needed < 128 ? 128 : needed;
            if (*line && *capacity <= SIZE_MAX / 2 && grown < *capacity * 2) grown = *capacity * 2;
            char *next = realloc(*line, grown);
            if (!next) return stream_error(stream, ENOMEM);
            *line = next; *capacity = grown;
        }
        (*line)[length++] = ch;
        if (extra) length += fread(*line + length, 1, extra, stream);
        if (ch == (unsigned char)delimiter || end) break;
    }
    (*line)[length] = 0;
    return (ssize_t)length;
}

ssize_t ios_getline(char **line, size_t *capacity, FILE *stream) {
    return ios_getdelim(line, capacity, '\n', stream);
}

typedef struct stream_line {
    FILE *stream;
    char *line;
    wchar_t *wide;
    size_t wide_capacity;
    size_t capacity;
    struct stream_line *next;
} stream_line;
static pthread_key_t lineKey;
static pthread_once_t lineOnce = PTHREAD_ONCE_INIT;
static int lineKeyError;
static void free_lines(void *context) {
    stream_line *entry = context;
    while (entry) { stream_line *next = entry->next; free(entry->line); free(entry->wide); free(entry); entry = next; }
}
static void init_line_key(void) { lineKeyError = pthread_key_create(&lineKey, free_lines); }
char *ios_fgetln(FILE *stream, size_t *length) {
    if (!stream || !length) { errno = EINVAL; return NULL; }
    *length = 0;
    pthread_once(&lineOnce, init_line_key);
    if (lineKeyError) { stream_error(stream, lineKeyError); return NULL; }
    stream_line *entries = pthread_getspecific(lineKey), *entry = entries;
    while (entry && entry->stream != stream) entry = entry->next;
    if (!entry) {
        entry = calloc(1, sizeof(*entry));
        if (!entry) { stream_error(stream, ENOMEM); return NULL; }
        entry->stream = stream; entry->next = entries;
        int error = pthread_setspecific(lineKey, entry);
        if (error) { free(entry); stream_error(stream, error); return NULL; }
    }
    ssize_t count = ios_getline(&entry->line, &entry->capacity, stream);
    if (count < 0) return NULL;
    *length = count;
    return entry->line;
}

wchar_t *ios_fgetwln(FILE *stream, size_t *length) {
    if (!stream || !length) { errno = EINVAL; return NULL; }
    size_t bytes;
    char *line = ios_fgetln(stream, &bytes);
    *length = 0;
    if (!line) return NULL;
    stream_line *entry = pthread_getspecific(lineKey);
    while (entry->stream != stream) entry = entry->next;
    if (bytes > SIZE_MAX / sizeof(wchar_t) - 1) { stream_error(stream, EOVERFLOW); return NULL; }
    if (entry->wide_capacity < bytes + 1) {
        wchar_t *wide = realloc(entry->wide, (bytes + 1) * sizeof(*wide));
        if (!wide) { stream_error(stream, ENOMEM); return NULL; }
        entry->wide = wide; entry->wide_capacity = bytes + 1;
    }
    mbstate_t state = {0};
    size_t offset = 0;
    while (offset < bytes) {
        wchar_t ch;
        size_t count = mbrtowc(&ch, line + offset, bytes - offset, &state);
        if (count == (size_t)-1 || count == (size_t)-2) { stream_error(stream, EILSEQ); return NULL; }
        entry->wide[(*length)++] = ch;
        offset += count ?: 1;
    }
    entry->wide[*length] = 0;
    return entry->wide;
}

int ios_puts(const char *s) {
    if (thread_stdout == NULL) thread_stdout = stdout;
    if (ios_sessionCancelRequested()) {
        errno = EINTR;
        return EOF;
    }
    // puts adds a newline at the end.
    int returnValue = fputs(s, thread_stdout);
    fputc('\n', thread_stdout);
    return returnValue;
}
int ios_fputs(const char* s, FILE *stream) {
#ifdef debugPrint
    return fputs(s, stderr);
#endif
    if (stream != NULL && ios_should_abort_stdio_write(stream)) {
        return EOF;
    }
    if (thread_stdout == NULL) thread_stdout = stdout;
    if (thread_stderr == NULL) thread_stderr = stderr;
    if (fileno(stream) == STDOUT_FILENO) return fputs(s, thread_stdout);
    if (fileno(stream) == STDERR_FILENO) return fputs(s, thread_stderr);
    return fputs(s, stream);
}
int ios_fputc(int c, FILE *stream) {
#ifdef debugPrint
    return fputc(c, stderr);
#endif
    if (stream != NULL && ios_should_abort_stdio_write(stream)) {
        return EOF;
    }
    if (thread_stdout == NULL) thread_stdout = stdout;
    if (thread_stderr == NULL) thread_stderr = stderr;
    if (fileno(stream) == STDOUT_FILENO) return fputc(c, thread_stdout);
    if (fileno(stream) == STDERR_FILENO) return fputc(c, thread_stderr);
    return fputc(c, stream);
}

#include <assert.h>

int ios_putw(int w, FILE *stream) {
    if (stream != NULL && ios_should_abort_stdio_write(stream)) {
        return EOF;
    }
    if (thread_stdout == NULL) thread_stdout = stdout;
    if (thread_stderr == NULL) thread_stderr = stderr;
    if (fileno(stream) == STDOUT_FILENO) return putw(w, thread_stdout);
    if (fileno(stream) == STDERR_FILENO) return putw(w, thread_stderr);
    return putw(w, stream);
}

// Fake process IDs to go with fake forking:
// You will still need to edit your code to make sure you go through both branches.
#define IOS_MAX_THREADS 128
static _Atomic(pthread_t) thread_ids[IOS_MAX_THREADS];
static int previousPid[IOS_MAX_THREADS];

static __thread pid_t current_pid = 0;
// We need to lock current_pid during operations
pthread_mutex_t pid_mtx = PTHREAD_MUTEX_INITIALIZER;
static pid_t last_allocated_pid = 0;




inline pthread_t ios_getThreadId(pid_t pid) {
    // return ios_getLastThreadId(); // previous behaviour
    if (pid < 0 || pid >= IOS_MAX_THREADS) return NULL;
    return thread_ids[pid];
}

// Kept for binary compatibility. Directory state belongs to the session,
// never to a PID slot allocated before a command has acquired the cwd.
void newPreviousDirectory(void) {}

// Reserve one positive slot. Cleanup releases slots under the same mutex,
// so never wait here for another worker to finish. Keep the parent pid
// unchanged on failure.
static pid_t ios_nextAvailablePid(void) {
    pthread_mutex_lock(&pid_mtx);
    for (int remaining = IOS_MAX_THREADS - 1; remaining > 0; --remaining) {
        pid_t candidate = last_allocated_pid % (IOS_MAX_THREADS - 1) + 1;
        last_allocated_pid = candidate;
        if (thread_ids[candidate] != NULL) continue;
        previousPid[candidate] = current_pid;
        thread_ids[candidate] = (pthread_t)-1;
        current_pid = candidate;
        pthread_mutex_unlock(&pid_mtx);
        return candidate;
    }
    pthread_mutex_unlock(&pid_mtx);
    errno = EAGAIN;
    return -1;
}

inline void ios_storeThreadId(pthread_t thread) {
    // Two callers, two semantics. In both cases we only act when sentinel == -1
    // (i.e. an ios_fork() actually advanced current_pid for this thread):
    //
    // 1. run_function passes its own pthread_self() at the START of an
    //    asynchronous command. We record the thread id; ios_releaseThread()
    //    restore current_pid and clear the slot when the command finishes.
    //
    // 2. The synchronous-release sites pass 0 — ios_system early returns and
    //    the wrappers in ios_shell_parser.m / ios_pipeline.m that consume the
    //    outer fork's slot synchronously without a run_function dispatch.
    //    We mirror ios_releaseThread here: restore current_pid to the parent
    //    and clear the slot.
    //
    // We take pid_mtx briefly here, same-thread lock+unlock — no cross-thread
    // unlock UB like the original "lock-acquired-by-parent, unlocked-by-worker"
    // pattern. The lock serializes our mutations of the shared per-pid arrays
    // (thread_ids, previousPid) against concurrent ios_nextAvailablePid, which
    // also reads/writes those arrays under pid_mtx. Without this, on ARM's
    // relaxed memory model an allocator could scan a stale thread_ids[] or
    // see a torn previousPid[] update relative to its sentinel transition.
    pthread_mutex_lock(&pid_mtx);
    if (thread_ids[current_pid] == (pthread_t)-1) {
        if (thread == 0) {
            pid_t released = current_pid;
            current_pid = previousPid[released];
            thread_ids[released] = 0;
        } else {
            thread_ids[current_pid] = thread;
        }
    }
    pthread_mutex_unlock(&pid_mtx);
}

char* libc_getenv(const char* variableName) {
    // Use new thread-safe per-thread environment manager
    return ios_env_getenv(variableName);
}

extern void set_session_errno(int n);
int ios_setenv(const char *name, const char *value, int overwrite) {
    return ios_env_setenv(name, value, overwrite);
}

int ios_unsetenv(const char *name) {
    return ios_env_unsetenv(name);
}

int ios_putenv(char *string) {
    const char *separator = string ? strchr(string, '=') : NULL;
    if (!separator || separator == string) {
        errno = EINVAL;
        return -1;
    }
    char *name = strndup(string, separator - string);
    if (!name) return -1;
    int result = ios_setenv(name, separator + 1, 1);
    free(name);
    return result;
}

// The simulated pid is for wait/kill only. A worker inherits its environment
// explicitly, even when a command is invoked without ios_fork().
void storeEnvironment(char *envp[]) {
    ios_env_replace(envp);
}

void clearEnvironment(pid_t pid) {
    if (ios_env_replace(NULL) < 0) ios_exit(1);
}

char **environmentVariables(pid_t pid) {
    return ios_env_get_environ();
}

int ios_command_close(int fd) {
    if (fd >= 0 && (fd <= STDERR_FILENO ||
        (thread_stdin && fd == fileno(thread_stdin)) ||
        (thread_stdout && fd == fileno(thread_stdout)) ||
        (thread_stderr && fd == fileno(thread_stderr)))) return 0;
    return close(fd);
}

int ios_command_fclose(FILE *stream) {
    if (stream == stdin || stream == stdout || stream == stderr ||
        stream == thread_stdin || stream == thread_stdout || stream == thread_stderr)
        return 0;
    return ios_pclose(stream);
}

void ios_releaseThread(pthread_t thread) {
    if (thread == NULL) return;
    pthread_mutex_lock(&pid_mtx);
    for (int p = 0; p < IOS_MAX_THREADS; p++) {
        if (thread_ids[p] == thread) {
            current_pid = previousPid[p];
            thread_ids[p] = NULL;
            pthread_mutex_unlock(&pid_mtx);
            return;
        }
    }
    pthread_mutex_unlock(&pid_mtx);
}

void ios_releaseBackgroundThread(pthread_t thread) {
    ios_releaseThread(thread);
}

void ios_releaseThreadId(pid_t pid) {
    if (pid <= 0 || pid >= IOS_MAX_THREADS) return;
    pthread_mutex_lock(&pid_mtx);
    if (thread_ids[pid] != 0) {
        current_pid = previousPid[pid];
        thread_ids[pid] = 0;
    }
    pthread_mutex_unlock(&pid_mtx);
}

pid_t ios_currentPid(void) {
    return current_pid;
}

void ios_setCurrentPid(pid_t pid) {
    current_pid = pid;
}

// Note to self: do not redefine getpid() unless you have a way to make it consistent even when a "process" starts a new thread.
// 0MQ and asyncio rely on this.
pid_t fork(void) { return ios_nextAvailablePid(); } // increases current_pid by 1.
pid_t ios_fork(void) { return ios_nextAvailablePid(); } // increases current_pid by 1.
pid_t vfork(void) { return ios_nextAvailablePid(); }

// simple replacement of waitpid for swift programs
// We use "optnone" to prevent optimization, otherwise the while loops never end.
__attribute__ ((optnone)) void ios_waitpid(pid_t pid) {

    executeWebAssemblyCommandsInOrder();

    pthread_t threadToWaitFor;
    // Old system: no explicit pid, just store last thread Id.
    if ((pid == -1) || (pid == 0)) {
        threadToWaitFor = ios_getLastThreadId();
        while (threadToWaitFor != 0) {
            threadToWaitFor = ios_getLastThreadId();
        }
        return;
    }
    // New system: thread Id is store with pid:
    threadToWaitFor = ios_getThreadId(pid);
    while (threadToWaitFor != 0) {
        // -1: not started, >0 started, not finished, 0: finished
        threadToWaitFor = ios_getThreadId(pid);
    }
    // fprintf(stderr, "Returning from ios_waitpid for %d \n", pid);
    return;
}

__attribute__ ((optnone)) pid_t waitpid(pid_t pid, int *stat_loc, int options) {
    // pthread_join won't work,  because the thread might have been detached.
    // (and you can't re-join a detached thread).
    // -1 = the call waits for any child process (not good yet)
    //  0 = the call waits for any child process in the process group of the caller
    
    if (options && WNOHANG) {
        executeWebAssemblyCommandsInOrder(); // start executing webAssembly commands
        // WNOHANG: just check that the process is still running:
        pthread_t threadToWaitFor;
        if ((pid == -1) || (pid == 0)) threadToWaitFor = ios_getLastThreadId();
        else threadToWaitFor = ios_getThreadId(pid);
        if (threadToWaitFor != 0) // the process is still running
            return 0;
        else {
            if (stat_loc) *stat_loc = W_EXITCODE(ios_getCommandStatus(), 0);
            fflush(thread_stdout);
            fflush(thread_stderr);
            return pid; // was "-1". See man page and https://github.com/holzschu/ios_system/issues/89
        }
    } else {
        // Wait until the process is terminated:
        ios_waitpid(pid);
        if (stat_loc) *stat_loc = W_EXITCODE(ios_getCommandStatus(), 0);
        return pid;
    }
}

// The previous function is designed to override the standard version of waitpid.
// With Python 3.13, it doesn't work and the standard version is called instead.
// When that happens, we explicitly call this function (a copy of the previous one).
__attribute__ ((optnone)) pid_t ios_full_waitpid(pid_t pid, int *stat_loc, int options) {
    // pthread_join won't work,  because the thread might have been detached.
    // (and you can't re-join a detached thread).
    // -1 = the call waits for any child process (not good yet)
    //  0 = the call waits for any child process in the process group of the caller
    
    if (options && WNOHANG) {
        executeWebAssemblyCommandsInOrder(); // start executing webAssembly commands
        // WNOHANG: just check that the process is still running:
        pthread_t threadToWaitFor;
        if ((pid == -1) || (pid == 0)) threadToWaitFor = ios_getLastThreadId();
        else threadToWaitFor = ios_getThreadId(pid);
        if (threadToWaitFor != 0) // the process is still running
            return 0;
        else {
            if (stat_loc) *stat_loc = W_EXITCODE(ios_getCommandStatus(), 0);
            fflush(thread_stdout);
            fflush(thread_stderr);
            return pid; // was "-1". See man page and https://github.com/holzschu/ios_system/issues/89
        }
    } else {
        // Wait until the process is terminated:
        ios_waitpid(pid);
        if (stat_loc) *stat_loc = W_EXITCODE(ios_getCommandStatus(), 0);
        return pid;
    }
}



//
void vwarn(const char *fmt, va_list args)
{
    if (thread_stderr == NULL) thread_stderr = stderr;
    fputs(ios_progname(), thread_stderr);
    if (fmt != NULL)
    {
        fputs(": ", thread_stderr);
        vfprintf(thread_stderr, fmt, args);
    }
    fputs(": ", thread_stderr);
    fputs(strerror(errno), thread_stderr);
    putc('\n', thread_stderr);
}

void vwarnx(const char *fmt, va_list args)
{
    if (thread_stderr == NULL) thread_stderr = stderr;
    fputs(ios_progname(), thread_stderr);
    fputs(": ", thread_stderr);
    if (fmt != NULL)
        vfprintf(thread_stderr, fmt, args);
    putc('\n', thread_stderr);
}
// void err(int eval, const char *fmt, ...);
void err(int eval, const char *fmt, ...) {
    if (fmt != NULL) {
        va_list argptr;
        va_start(argptr, fmt);
        vwarn(fmt, argptr);
        va_end(argptr);
    }
    ios_exit(eval);
}
// void errc(int eval, int errorcode, const char *fmt, ...);
void errc(int eval, int errorcode, const char *fmt, ...) {
    if (thread_stderr == NULL) thread_stderr = stderr;
    if (fmt != NULL) {
        va_list argptr;
        va_start(argptr, fmt);
        fputs(ios_progname(), thread_stderr);
        fputs(": ", thread_stderr);
        vfprintf(thread_stderr, fmt, argptr);
        fputs(": ", thread_stderr);
        fputs(strerror(errorcode), thread_stderr);
        putc('\n', thread_stderr);
        va_end(argptr);
    }
    ios_exit(eval);
}
//     void errx(int eval, const char *fmt, ...);
void errx(int eval, const char *fmt, ...) {
    if (fmt != NULL) {
        va_list argptr;
        va_start(argptr, fmt);
        vwarnx(fmt, argptr);
        va_end(argptr);
    }
    ios_exit(eval);
}
//   void warn(const char *fmt, ...);
void warn(const char *fmt, ...) {
    if (fmt != NULL) {
        va_list argptr;
        va_start(argptr, fmt);
        vwarn(fmt, argptr);
        va_end(argptr);
    }
}
//   void warnx(const char *fmt, ...);
void warnx(const char *fmt, ...) {
    if (fmt != NULL) {
        va_list argptr;
        va_start(argptr, fmt);
        vwarnx(fmt, argptr);
        va_end(argptr);
    }
}
// void warnc(int code, const char *fmt, ...);
void warnc(int code, const char *fmt, ...) {
    if (thread_stderr == NULL) thread_stderr = stderr;
    fputs(ios_progname(), thread_stderr);
    if (fmt != NULL)
    {
        va_list argptr;
        va_start(argptr, fmt);
        fputs(": ", thread_stderr);
        vfprintf(thread_stderr, fmt, argptr);
        va_end(argptr);
    }
    fputs(": ", thread_stderr);
    fputs(strerror(code), thread_stderr);
    putc('\n', thread_stderr);
}

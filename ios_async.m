#include "ios_trace.h"
/*
 * ios_async.c
 * Asynchronous command execution implementation
 */

#include "ios_async.h"
#include "ios_system.h"
#include "ios_session_manager.h"
#include "ios_shell_parser.h"
#include <unistd.h>
#include <stdlib.h>
#include <string.h>
#include <stdatomic.h>
#include <pthread.h>
#include <signal.h>
#include <errno.h>
#include <time.h>
#include <stdio.h>

// Command handle structure
struct _ios_command_handle {
    char* command;                          // Command string
    pid_t pid;                              // Process ID
    pthread_t thread_id;                    // Execution thread

    // I/O streams
    FILE* input;
    FILE* output;
    FILE* error;
    void* session;
    bool owns_session;
    bool owns_streams;
    bool cleanup_pending; // Protected by mutex; blocks the next session dispatch.

    // Status tracking
    _Atomic(ios_command_status_t) status;   // Current status
    _Atomic(int) exit_code;                 // Exit code when done
    _Atomic(bool) kill_requested;           // Cooperative kill requested

    // Synchronization
    pthread_mutex_t mutex;                  // Protects mutable state
    pthread_cond_t done;                    // Signaled when command completes

    // Completion callback
    ios_command_callback_t callback;
    void* callback_data;
    bool callback_invoked;

    // Timeout support
    int timeout_ms;
    uint64_t deadline_ns;
    uint64_t submitted_generation;
    sessionParameters *active_session;  // Borrowed while dispatch owns the session
    ios_cancel_scope_t *cancel;
    bool worker_done;

    // Reference counting for safe cleanup
    _Atomic(int) ref_count;
};

// Forward declarations
static void* command_thread_func(void* arg);
static void invoke_callback_if_set(ios_command_t* cmd, int exit_code);
static bool check_timeout(ios_command_t* cmd) {
    return cmd->timeout_ms >= 0 && clock_gettime_nsec_np(CLOCK_MONOTONIC) >= cmd->deadline_ns;
}

// A command waiting for another session's cwd has no worker to signal yet.
static __thread ios_command_t *pendingCommand;
bool ios_async_should_stop(void) {
    return pendingCommand && (atomic_load(&pendingCommand->kill_requested) || check_timeout(pendingCommand));
}

// Serialize registration with timeout/kill. Session cancellation is checked
// against submission time, including while the command was waiting for cwd.
int ios_async_begin_dispatch(sessionParameters *session) {
    ios_command_t *cmd = pendingCommand;
    if (!cmd) {
        ios_session_clear_cancel(session);
        return ios_sessionCancelRequested() ? 130 : 0;
    }
    pthread_mutex_lock(&cmd->mutex);
    int result = 0;
    if (ios_async_should_stop()) {
        result = 130;
    } else {
        cmd->active_session = session;
        cmd->cancel = ios_current_cancel = ios_session_begin_async(session, cmd->submitted_generation);
        if (cmd->cancel) {
            atomic_fetch_add(&cmd->ref_count, 1);
            cmd->cancel->async_command = cmd;
        }
        if (!cmd->cancel) result = 1;
        else if (ios_sessionCancelRequested()) result = 130;
    }
    pthread_mutex_unlock(&cmd->mutex);
    return result;
}

// Called with cmd->mutex held. A command timeout never cancels a sibling
// or relies on the next dispatch leaving the session wake byte untouched.
static void request_stop(ios_command_t *cmd) {
    atomic_store(&cmd->kill_requested, true);
    if (cmd->cancel) ios_cancel_request(cmd->cancel);
}

static void defer_cleanup(ios_command_t *cmd) {
    if (cmd->active_session && !cmd->cleanup_pending) {
        cmd->cleanup_pending = true;
        atomic_fetch_add(&cmd->active_session->deferred_cleanups, 1);
    }
}

static void expire_command(ios_command_t *cmd) {
    ios_command_status_t status = atomic_load(&cmd->status);
    if (status != IOS_CMD_PENDING && status != IOS_CMD_RUNNING) return;
    request_stop(cmd);
    defer_cleanup(cmd);
    atomic_store(&cmd->status, IOS_CMD_TIMEOUT);
    pthread_cond_broadcast(&cmd->done);
}

// Safe cleanup may need to wait for cwd after the user-facing wait finishes.
// Private streams and the worker reference keep that deferred cleanup alive.
static void publish_cancelled(ios_command_t *cmd) {
    if (!cmd->owns_streams && (cmd->input || cmd->output || cmd->error)) return;
    defer_cleanup(cmd);
    atomic_store(&cmd->exit_code, 130);
    atomic_store(&cmd->status, IOS_CMD_KILLED);
    pthread_cond_broadcast(&cmd->done);
}

void ios_async_observe_cancellation(ios_cancel_scope_t *scope) {
    ios_command_t *cmd = scope ? scope->async_command : NULL;
    if (!cmd || !atomic_load(&scope->requested)) return;
    pthread_mutex_lock(&cmd->mutex);
    ios_command_status_t status = atomic_load(&cmd->status);
    if (status == IOS_CMD_RUNNING || status == IOS_CMD_PENDING) {
        if (check_timeout(cmd)) expire_command(cmd);
        else {
            atomic_store(&cmd->kill_requested, true);
            publish_cancelled(cmd);
        }
    }
    pthread_mutex_unlock(&cmd->mutex);
}

// A timed wait can return before the worker stops using its FILEs. Duplicate
// caller-supplied descriptors before starting, preserving merged stdout/stderr.
static FILE *copy_stream(FILE *stream, const char *mode) {
    if (!stream) return NULL;
    if (*mode == 'w' && fflush(stream) != 0) return NULL;
    int fd = dup(fileno(stream));
    if (fd < 0) return NULL;
    FILE *copy = fdopen(fd, mode);
    if (!copy) close(fd);
    else setvbuf(copy, NULL, _IONBF, 0);
    return copy;
}

static void close_streams(ios_command_t *cmd) {
    if (!cmd->owns_streams) return;
    if (cmd->input) fclose(cmd->input);
    if (cmd->error && cmd->error != cmd->output) fclose(cmd->error);
    if (cmd->output) fclose(cmd->output);
}

/**
 * Get default async options
 */
ios_async_options_t ios_async_default_options(void) {
    ios_async_options_t opts = {
        .input = NULL,
        .output = NULL,
        .error = NULL,
        .session = NULL,
        .callback = NULL,
        .callback_data = NULL,
        .timeout_ms = -1
    };
    return opts;
}

/**
 * Command execution thread
 */
static void* command_thread_func(void* arg) {
    ios_command_t* cmd = (ios_command_t*)arg;

    pthread_mutex_lock(&cmd->mutex);
    if (atomic_load(&cmd->status) == IOS_CMD_PENDING)
        atomic_store(&cmd->status, IOS_CMD_RUNNING);
    pthread_mutex_unlock(&cmd->mutex);

    // Switch to the correct session context BEFORE setting up streams
    // This is critical for ios_kill_session() to find the right thread
    if (cmd->session != NULL) {
        extern void ios_switchSession(const void* sessionId);
        ios_switchSession(cmd->session);
    }

    // Set up thread-local I/O streams
    extern __thread FILE* thread_stdin;
    extern __thread FILE* thread_stdout;
    extern __thread FILE* thread_stderr;

    thread_stdin = cmd->input ? cmd->input : stdin;
    thread_stdout = cmd->output ? cmd->output : stdout;
    thread_stderr = cmd->error ? cmd->error : stderr;

    // Execute the command
    pendingCommand = cmd;
    int result = ios_run_synchronously(cmd->command);
    pendingCommand = NULL;
    pthread_mutex_lock(&cmd->mutex);
    if (cmd->cancel) {
        if (atomic_load(&cmd->cancel->requested)) atomic_store(&cmd->kill_requested, true);
        ios_session_end_async(cmd->active_session, cmd->cancel);
        cmd->cancel = ios_current_cancel = NULL;
    }
    if (cmd->cleanup_pending) {
        atomic_fetch_sub(&cmd->active_session->deferred_cleanups, 1);
        cmd->cleanup_pending = false;
    }
    cmd->active_session = NULL;
    pthread_mutex_unlock(&cmd->mutex);
    thread_stdin = thread_stdout = thread_stderr = NULL;
    close_streams(cmd);

    if (cmd->owns_session) {
        ios_closeSession(cmd->session);
    } else {
        ios_releaseCurrentSession();
    }

    pthread_mutex_lock(&cmd->mutex);

    // A late worker must never replace an already-observed timeout.
    ios_command_status_t status;
    if (atomic_load(&cmd->status) == IOS_CMD_KILLED) {
        status = IOS_CMD_KILLED;
        result = 130;
    } else if (atomic_load(&cmd->status) == IOS_CMD_TIMEOUT || check_timeout(cmd)) {
        status = IOS_CMD_TIMEOUT;
        result = -1;
    } else if (atomic_load(&cmd->kill_requested)) {
        status = IOS_CMD_KILLED;
        result = 130;
    } else {
        status = result == 0 ? IOS_CMD_COMPLETED : IOS_CMD_FAILED;
    }
    atomic_store(&cmd->exit_code, result);
    atomic_store(&cmd->status, status);
    cmd->worker_done = true;

    // Signal completion
    pthread_cond_broadcast(&cmd->done);

    pthread_mutex_unlock(&cmd->mutex);

    // Invoke callback if set
    invoke_callback_if_set(cmd, result);

    ios_command_release(cmd);

    return NULL;
}

/**
 * Invoke completion callback if set
 */
static void invoke_callback_if_set(ios_command_t* cmd, int exit_code) {
    pthread_mutex_lock(&cmd->mutex);

    if (cmd->callback && !cmd->callback_invoked) {
        cmd->callback_invoked = true;
        ios_command_callback_t callback = cmd->callback;
        void *data = cmd->callback_data;
        pthread_mutex_unlock(&cmd->mutex);

        // Invoke callback without holding mutex (avoid deadlock)
        callback(cmd, exit_code, data);
    } else {
        pthread_mutex_unlock(&cmd->mutex);
    }
}

/**
 * Execute command asynchronously
 */
ios_command_t* ios_system_async(const char* command, const ios_async_options_t* options) {
    if (!command) {
        return NULL;
    }

    // Allocate command handle
    ios_command_t* cmd = calloc(1, sizeof(ios_command_t));
    if (!cmd) {
        return NULL;
    }

    cmd->submitted_generation = ios_cancel_generation();

    // Copy command string
    cmd->command = strdup(command);
    if (!cmd->command) {
        free(cmd);
        return NULL;
    }

    // Initialize I/O streams
    const void* session_id = ios_getContext();
    bool owns_session = false;
    if (options) {
        cmd->input = options->input;
        cmd->output = options->output;
        cmd->error = options->error;
        if (options->session != NULL) {
            session_id = options->session;
        }
        if (session_id == NULL) {
            session_id = cmd;
            owns_session = true;
        }
        cmd->session = (void*)session_id;
        cmd->callback = options->callback;
        cmd->callback_data = options->callback_data;
        cmd->timeout_ms = options->timeout_ms;
    } else {
        cmd->input = NULL;
        cmd->output = NULL;
        cmd->error = NULL;
        if (session_id == NULL) {
            session_id = cmd;
            owns_session = true;
        }
        cmd->session = (void*)session_id;
        cmd->callback = NULL;
        cmd->callback_data = NULL;
        cmd->timeout_ms = -1;
    }

    if (cmd->timeout_ms >= 0)
        cmd->deadline_ns = clock_gettime_nsec_np(CLOCK_MONOTONIC) +
                           (uint64_t)cmd->timeout_ms * 1000000;
    FILE *input = cmd->input, *output = cmd->output, *error = cmd->error;
    // Descriptor-backed streams can outlive an early cancellation result.
    // Preserve the borrowing contract for custom funopen streams and buffered
    // input, whose unread bytes cannot be reproduced by duplicating an fd.
    bool copyable = (!input || (fileno(input) >= 0 && input->_r == 0)) &&
                    (!output || fileno(output) >= 0) && (!error || fileno(error) >= 0);
    if (copyable || cmd->timeout_ms >= 0) {
        cmd->owns_streams = true;
        cmd->input = copy_stream(input, "r");
        cmd->output = copy_stream(output, "w");
        cmd->error = error == output ? cmd->output : copy_stream(error, "w");
        if ((input && !cmd->input) || (output && !cmd->output) || (error && !cmd->error)) {
            close_streams(cmd);
            free(cmd->command);
            free(cmd);
            return NULL;
        }
    }

    // Initialize synchronization
    pthread_mutex_init(&cmd->mutex, NULL);
    pthread_cond_init(&cmd->done, NULL);
    cmd->callback_invoked = false;
    cmd->owns_session = owns_session;

    // Initialize status
    atomic_init(&cmd->status, IOS_CMD_PENDING);
    atomic_init(&cmd->exit_code, -1);
    atomic_init(&cmd->kill_requested, false);
    // Reserve both references before publishing the handle. Even an immediate
    // timeout followed by release must leave the detached worker's reference.
    atomic_init(&cmd->ref_count, 2);

    // Create execution thread
    if (pthread_create(&cmd->thread_id, NULL, command_thread_func, cmd) != 0) {
        // Only log errors, not routine operations
        IOS_TRACE(@"[ios_async] Failed to create thread for command: %s", command);
        close_streams(cmd);
        free(cmd->command);
        pthread_mutex_destroy(&cmd->mutex);
        pthread_cond_destroy(&cmd->done);
        free(cmd);
        return NULL;
    }

    pthread_detach(cmd->thread_id);

    return cmd;
}

/**
 * Wait for command to complete
 */
int ios_command_wait(ios_command_t* cmd) {
    if (!cmd) {
        return -1;
    }

    pthread_mutex_lock(&cmd->mutex);

    // Wait for completion
    while (atomic_load(&cmd->status) == IOS_CMD_PENDING ||
           atomic_load(&cmd->status) == IOS_CMD_RUNNING) {

        if (cmd->timeout_ms < 0) {
            pthread_cond_wait(&cmd->done, &cmd->mutex);
            continue;
        }

        uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
        if (now >= cmd->deadline_ns) {
            expire_command(cmd);
            break;
        }
        uint64_t remaining = cmd->deadline_ns - now;
        struct timespec interval = { remaining / 1000000000, remaining % 1000000000 };
        pthread_cond_timedwait_relative_np(&cmd->done, &cmd->mutex, &interval);
    }

    int exit_code = atomic_load(&cmd->exit_code);
    pthread_mutex_unlock(&cmd->mutex);

    return exit_code;
}

/**
 * Try to wait for command (non-blocking)
 */
bool ios_command_try_wait(ios_command_t* cmd, int* exit_code) {
    if (!cmd) {
        return false;
    }

    ios_command_status_t status = ios_command_get_status(cmd);

    if (status == IOS_CMD_PENDING || status == IOS_CMD_RUNNING) {
        return false;  // Still running
    }

    // Command is done
    if (exit_code) {
        *exit_code = atomic_load(&cmd->exit_code);
    }

    return true;
}

/**
 * Get current command status
 */
ios_command_status_t ios_command_get_status(ios_command_t* cmd) {
    if (!cmd) {
        return IOS_CMD_FAILED;
    }

    ios_command_status_t status = atomic_load(&cmd->status);
    if ((status == IOS_CMD_PENDING || status == IOS_CMD_RUNNING) && check_timeout(cmd)) {
        pthread_mutex_lock(&cmd->mutex);
        expire_command(cmd);
        status = atomic_load(&cmd->status);
        pthread_mutex_unlock(&cmd->mutex);
    }
    return status;
}

/**
 * Get command exit code (if completed)
 */
int ios_command_get_exit_code(ios_command_t* cmd) {
    if (!cmd) {
        return -1;
    }

    ios_command_status_t status = ios_command_get_status(cmd);

    if (status == IOS_CMD_PENDING || status == IOS_CMD_RUNNING) {
        return -1;  // Not finished yet
    }

    return atomic_load(&cmd->exit_code);
}

/**
 * Get command PID
 */
pid_t ios_command_get_pid(ios_command_t* cmd) {
    return cmd ? cmd->pid : -1;
}

/**
 * Get command string
 */
const char* ios_command_get_string(ios_command_t* cmd) {
    return cmd ? cmd->command : NULL;
}

/**
 * Kill running command
 */
int ios_command_kill(ios_command_t* cmd) {
    if (!cmd) {
        return -1;
    }

    pthread_mutex_lock(&cmd->mutex);

    ios_command_status_t status = atomic_load(&cmd->status);

    if (status != IOS_CMD_RUNNING && status != IOS_CMD_PENDING) {
        pthread_mutex_unlock(&cmd->mutex);
        return 0;  // Already finished
    }

    request_stop(cmd);
    pthread_mutex_unlock(&cmd->mutex);
    return 0;
}

/**
 * Release command handle
 */
void ios_command_release(ios_command_t* cmd) {
    if (!cmd) {
        return;
    }

    // Decrement reference count
    int prev_count = atomic_fetch_sub(&cmd->ref_count, 1);
    if (prev_count > 1) {
        return;  // Still has references
    }

    // Free resources
    free(cmd->command);
    pthread_mutex_destroy(&cmd->mutex);
    pthread_cond_destroy(&cmd->done);
    free(cmd);
}

/**
 * Set completion callback
 */
int ios_command_set_callback(ios_command_t* cmd, ios_command_callback_t callback, void* user_data) {
    if (!cmd) {
        return -1;
    }

    pthread_mutex_lock(&cmd->mutex);

    cmd->callback = callback;
    cmd->callback_data = user_data;

    // If command already finished and callback not yet invoked, invoke it now
    bool already_done = cmd->worker_done;
    bool not_invoked = !cmd->callback_invoked;

    pthread_mutex_unlock(&cmd->mutex);

    if (already_done && not_invoked && callback) {
        int exit_code = atomic_load(&cmd->exit_code);
        invoke_callback_if_set(cmd, exit_code);
    }

    return 0;
}

/**
 * Execute command and wait for completion (synchronous wrapper)
 */
int ios_system_sync(const char* command, const ios_async_options_t* options) {
    ios_command_t* cmd = ios_system_async(command, options);
    if (!cmd) {
        return -1;
    }

    int result = ios_command_wait(cmd);
    ios_command_release(cmd);

    return result;
}

/**
 * Execute command with timeout
 */
int ios_system_timeout(const char* command, const ios_async_options_t* options, int timeout_ms) {
    ios_async_options_t opts = options ? *options : ios_async_default_options();
    opts.timeout_ms = timeout_ms;

    return ios_system_sync(command, &opts);
}

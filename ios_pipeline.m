/*
 * ios_pipeline.c
 * Pipeline scheduler implementation
 */

#include "ios_pipeline.h"
#include "ios_shell_words.h"
#include "ios_shell_parser.h"
#include "ios_env_manager.h"
#include "ios_session_manager.h"
#include <errno.h>
#include <fcntl.h>
#include "ios_system.h"
#include "ios_thread_pool.h"
#include <stdlib.h>
#include <string.h>
#include <stdatomic.h>
#include <pthread.h>
#include <stdio.h>
#include <signal.h>
#include <unistd.h>

// Maximum stages in a pipeline
#define MAX_PIPELINE_STAGES 32

// Pipeline stage structure
struct _ios_pipeline_stage {
    ios_env_t *environment;
    ios_cancel_scope_t *cancel;
    char* command;                          // Command string
    FILE* stdin_stream;                     // Input stream
    FILE* stdout_stream;                    // Output stream
    FILE* stderr_stream;                    // Error stream
    int pipe_to_next[2];                    // POSIX pipe to next stage [read_fd, write_fd]
    pthread_t thread_id;                    // Thread ID
    _Atomic(ios_pipeline_stage_status_t) status;  // Current status
    _Atomic(int) exit_code;                 // Exit code when completed
    void* session;                          // Session context
    bool stdin_is_external;                 // true if provided by caller, don't close
    bool stdout_is_external;                // true if provided by caller, don't close
    bool stderr_is_external;                // true if provided by caller, don't close
};

// Pipeline structure
struct _ios_pipeline {
    ios_pipeline_stage_t stages[MAX_PIPELINE_STAGES];
    int num_stages;
    bool share_stderr;

    // Synchronization
    pthread_mutex_t mutex;
    pthread_cond_t all_complete;

    // Statistics
    _Atomic(int) running_count;
    _Atomic(int) completed_count;
    _Atomic(bool) all_started;
};

// Helper: Execute a single pipeline stage
static void* pipeline_stage_thread(void* arg) {
    ios_pipeline_stage_t* stage = (ios_pipeline_stage_t*)arg;

    ios_current_cancel = stage->cancel; // Borrowed until the stage is joined.
    // Mark as running
    atomic_store(&stage->status, IOS_STAGE_RUNNING);

    // Execute the command with redirected I/O
    // ios_system uses both child_* and thread_* variables:
    // - child_* are used to set up params->stdin/stdout/stderr (primary)
    // - thread_* are fallbacks and used during command execution
    extern __thread FILE* thread_stdin;
    extern __thread FILE* thread_stdout;
    extern __thread FILE* thread_stderr;

    // Switch to the correct session context so ios_system picks up
    // session-level state (tty fd, window size, environment, etc.)
    if (stage->session) {
        ios_switchSession(stage->session);
    }

    // Stage streams are borrowed by ios_system. The stage closes its
    // internal endpoints after the command (including substitutions) exits.
    thread_stdin = stage->stdin_stream;
    thread_stdout = stage->stdout_stream;
    thread_stderr = stage->stderr_stream;

    // The launching thread can be a command with its own environment.
    int result = 1;
    if (stage->environment && ios_env_use(stage->environment) == 0)
        result = ios_run_synchronously(stage->command);
    stage->environment = NULL;
    ios_env_cleanup_thread();

    ios_releaseCurrentSession();


    // Flush all output streams first to ensure data is written
    if (stage->stdout_stream) {
        fflush(stage->stdout_stream);
    }
    if (stage->stderr_stream && stage->stderr_stream != stage->stdout_stream) {
        fflush(stage->stderr_stream);
    }

    // Close only internally-created streams (buffered pipes between stages)
    // External streams (provided by caller) must NOT be closed here
    if (stage->stdout_stream && !stage->stdout_is_external &&
        stage->stdout_stream != stdout) {
        fclose(stage->stdout_stream);
        stage->stdout_stream = NULL;
    }

    if (stage->stderr_stream && !stage->stderr_is_external &&
        stage->stderr_stream != stderr &&
        stage->stderr_stream != stage->stdout_stream) {
        fclose(stage->stderr_stream);
        stage->stderr_stream = NULL;
    }

    // Close stdin if it was created internally (read end of previous stage's pipe)
    if (stage->stdin_stream && !stage->stdin_is_external &&
        stage->stdin_stream != stdin) {
        fclose(stage->stdin_stream);
        stage->stdin_stream = NULL;
    }

    // Update status and exit code
    atomic_store(&stage->exit_code, result);
    if (result == 0) {
        atomic_store(&stage->status, IOS_STAGE_COMPLETED);
    } else {
        atomic_store(&stage->status, IOS_STAGE_FAILED);
    }

    return NULL;
}

// Keep quotes in each stage for the subsequent ios_system call.
static int parse_pipeline(const char *command, char **stages, int limit, bool *share_stderr) {
    int count = 0;
    *share_stderr = false;
    const char *start = command;
    const char *p = command;
    char quote = 0;
    for (;;) {
        const char *end = p;
        if (*p) {
            if (!ios_shell_step(&p, &quote, NULL)) continue;
            if (*end == '&' && *p == '|') {
                *share_stderr = true;
                p++;
            } else if (*end == '|') {
                if (*p == '&') {
                    *share_stderr = true;
                    p++;
                }
            } else continue;
        }
        while (start < end && *start == ' ') start++;
        if (end > start) {
            if (count == limit) {
                errno = E2BIG;
                goto fail;
            }
            stages[count] = strndup(start, end - start);
            if (!stages[count]) goto fail;
            count++;
        }
        if (!*p) break;
        start = p;
    }
    return count;
fail:
    while (count) free(stages[--count]);
    return -1;
}

/**
 * Execute a pipeline
 */
ios_pipeline_t* ios_pipeline_execute(const char* command, const ios_pipeline_options_t* options) {
    if (!command || !options) {
        return NULL;
    }

    // Release any outer ios_fork() sentinel before dispatching pipeline
    // stages. Each stage runs on its own pthread and may itself call
    // ios_fork() (via substitution, ;, &&, ||, etc. inside the stage's
    // ios_system call). Those forks would deadlock on pid_mtx if a wrapping
    // caller still holds it from its own outer ios_fork(). No-op when no
    // outer fork is active.
    extern void ios_storeThreadId(pthread_t thread);
    ios_storeThreadId(0);

    ios_pipeline_t* pipeline = calloc(1, sizeof(ios_pipeline_t));
    if (!pipeline) {
        return NULL;
    }

    pthread_mutex_init(&pipeline->mutex, NULL);
    pthread_cond_init(&pipeline->all_complete, NULL);
    atomic_init(&pipeline->running_count, 0);
    atomic_init(&pipeline->completed_count, 0);
    atomic_init(&pipeline->all_started, false);

    // Parse pipeline into stages
    char* stage_commands[MAX_PIPELINE_STAGES];
    pipeline->num_stages = parse_pipeline(command, stage_commands, MAX_PIPELINE_STAGES,
                                          &pipeline->share_stderr);

    if (pipeline->num_stages <= 0) {
        if (errno == E2BIG)
            fprintf(options->error ?: stderr, "pipeline: maximum of %d stages exceeded\n", MAX_PIPELINE_STAGES);
        pthread_mutex_destroy(&pipeline->mutex);
        pthread_cond_destroy(&pipeline->all_complete);
        free(pipeline);
        return NULL;
    }

    // Initialize every ownership field before allocating any pipe. Cleanup
    // can then handle a partial pipeline without closing descriptor zero.
    for (int i = 0; i < pipeline->num_stages; i++) {
        ios_pipeline_stage_t *stage = &pipeline->stages[i];
        stage->command = stage_commands[i];
        stage->session = options->session;
        atomic_init(&stage->status, IOS_STAGE_PENDING);
        atomic_init(&stage->exit_code, 0);
        stage->pipe_to_next[0] = stage->pipe_to_next[1] = -1;
    }
    for (int i = 0; i < pipeline->num_stages; i++) {
        ios_pipeline_stage_t *stage = &pipeline->stages[i];
        stage->cancel = ios_cancel_capture();
        stage->environment = ios_env_snapshot();
        if (!stage->environment) goto fail;

        // Set up stdin
        if (i == 0) {
            // First stage: use provided input or stdin
            stage->stdin_stream = options->input ? options->input : stdin;
            stage->stdin_is_external = true;  // Provided by caller, don't close
        } else {
            // Read from previous stage's POSIX pipe (read end)
            int prev_read_fd = pipeline->stages[i-1].pipe_to_next[0];
            stage->stdin_stream = fdopen(prev_read_fd, "r");
            if (!stage->stdin_stream) goto fail;
            pipeline->stages[i-1].pipe_to_next[0] = -1;
            stage->stdin_is_external = false;  // We created this, we close it
        }

        // Set up stdout
        if (i == pipeline->num_stages - 1) {
            // Last stage: use provided output or stdout
            stage->stdout_stream = options->output ? options->output : stdout;
            stage->stdout_is_external = true;  // Provided by caller, don't close
        } else {
            // Even the FILE flush on the stage thread can encounter an
            // early reader exit. Suppress SIGPIPE on this endpoint only.
            if (pipe(stage->pipe_to_next) ||
                fcntl(stage->pipe_to_next[1], F_SETNOSIGPIPE, 1) < 0) goto fail;
            stage->stdout_stream = fdopen(stage->pipe_to_next[1], "w");
            if (!stage->stdout_stream) goto fail;
            stage->pipe_to_next[1] = -1;
            stage->stdout_is_external = false;  // We created this, we close it
        }

        // Set up stderr
        if (pipeline->share_stderr || i == pipeline->num_stages - 1) {
            // Share stderr with stdout, or use provided error stream for last stage
            if (i == pipeline->num_stages - 1 && options->error) {
                stage->stderr_stream = options->error;
                stage->stderr_is_external = true;  // Provided by caller, don't close
            } else {
                stage->stderr_stream = stage->stdout_stream;
                stage->stderr_is_external = true;  // stdout owns this shared stream
            }
        } else {
            // Each stage gets its own stderr (TODO: could be optimized)
            stage->stderr_stream = options->error ? options->error : stderr;
            stage->stderr_is_external = (options->error != NULL);  // External if provided
        }
    }

    // Launch all stages in parallel
    for (int i = 0; i < pipeline->num_stages; i++) {
        ios_pipeline_stage_t* stage = &pipeline->stages[i];

        // Create thread for this stage
        if (pthread_create(&stage->thread_id, NULL, pipeline_stage_thread, stage) != 0) {
            fprintf(stderr, "[ios_pipeline] Failed to create thread for stage %d\n", i);
            // Release both endpoints now so adjacent stages can finish.
            if (!stage->stdin_is_external) fclose(stage->stdin_stream);
            if (!stage->stdout_is_external) fclose(stage->stdout_stream);
            stage->stdin_stream = stage->stdout_stream = NULL;
            stage->thread_id = 0;
            atomic_store(&stage->status, IOS_STAGE_FAILED);
            atomic_store(&stage->exit_code, -1);
            atomic_fetch_add(&pipeline->completed_count, 1);
        } else {
            atomic_fetch_add(&pipeline->running_count, 1);
        }
    }

    atomic_store(&pipeline->all_started, true);

    return pipeline;

fail:
    fprintf(options->error ?: stderr, "pipeline: %s\n", strerror(errno));
    ios_pipeline_destroy(pipeline);
    return NULL;
}

/**
 * Wait for pipeline to complete
 */
int ios_pipeline_wait(ios_pipeline_t* pipeline, int timeout_ms) {
    if (!pipeline) {
        return -1;
    }

    // Wait for all stages to complete
    for (int i = 0; i < pipeline->num_stages; i++) {
        ios_pipeline_stage_t* stage = &pipeline->stages[i];

        if (stage->thread_id != 0) {
            pthread_join(stage->thread_id, NULL);
            stage->thread_id = 0;

            atomic_fetch_sub(&pipeline->running_count, 1);
            atomic_fetch_add(&pipeline->completed_count, 1);
        }
    }

    // Signal completion
    pthread_mutex_lock(&pipeline->mutex);
    pthread_cond_broadcast(&pipeline->all_complete);
    pthread_mutex_unlock(&pipeline->mutex);

    // Return exit code of last stage
    if (pipeline->num_stages > 0) {
        return atomic_load(&pipeline->stages[pipeline->num_stages - 1].exit_code);
    }

    return 0;
}

/**
 * Check if pipeline is complete
 */
bool ios_pipeline_is_complete(ios_pipeline_t* pipeline) {
    if (!pipeline) {
        return true;
    }

    return atomic_load(&pipeline->completed_count) == pipeline->num_stages;
}

/**
 * Get pipeline statistics
 */
int ios_pipeline_get_stats(ios_pipeline_t* pipeline, ios_pipeline_stats_t* stats) {
    if (!pipeline || !stats) {
        return -1;
    }

    stats->num_stages = pipeline->num_stages;
    stats->running_stages = atomic_load(&pipeline->running_count);
    stats->completed_stages = atomic_load(&pipeline->completed_count);
    stats->failed_stages = 0;
    stats->all_started = atomic_load(&pipeline->all_started);
    stats->all_completed = ios_pipeline_is_complete(pipeline);

    // Count failed stages
    for (int i = 0; i < pipeline->num_stages; i++) {
        ios_pipeline_stage_status_t status = atomic_load(&pipeline->stages[i].status);
        if (status == IOS_STAGE_FAILED || status == IOS_STAGE_KILLED) {
            stats->failed_stages++;
        }
    }

    return 0;
}

/**
 * Kill pipeline
 */
int ios_pipeline_kill(ios_pipeline_t* pipeline) {
    if (!pipeline) {
        return -1;
    }

    // Send termination signal to all running stages
    for (int i = 0; i < pipeline->num_stages; i++) {
        ios_pipeline_stage_t* stage = &pipeline->stages[i];
        ios_pipeline_stage_status_t status = atomic_load(&stage->status);

        if (status == IOS_STAGE_RUNNING && stage->thread_id != 0) {
            pthread_kill(stage->thread_id, SIGINT);
            atomic_store(&stage->status, IOS_STAGE_KILLED);
        }
    }

    return 0;
}

/**
 * Destroy pipeline
 */
void ios_pipeline_destroy(ios_pipeline_t* pipeline) {
    if (!pipeline) {
        return;
    }

    // Wait for completion if still running
    if (!ios_pipeline_is_complete(pipeline)) {
        ios_pipeline_wait(pipeline, -1);
    }

    // Free resources
    for (int i = 0; i < pipeline->num_stages; i++) {
        ios_pipeline_stage_t* stage = &pipeline->stages[i];

        if (stage->stdin_stream && !stage->stdin_is_external) fclose(stage->stdin_stream);
        if (stage->stdout_stream && !stage->stdout_is_external) fclose(stage->stdout_stream);
        ios_env_release(stage->environment);
        ios_cancel_release(stage->cancel);
        if (stage->command) {
            free(stage->command);
        }

        // Close any remaining pipe file descriptors
        // Note: fclose() in stage cleanup already closes the FDs via fdopen
        // but we close remaining unclaimed FDs here just in case
        if (stage->pipe_to_next[0] >= 0) {
            close(stage->pipe_to_next[0]);
            stage->pipe_to_next[0] = -1;
        }
        if (stage->pipe_to_next[1] >= 0) {
            close(stage->pipe_to_next[1]);
            stage->pipe_to_next[1] = -1;
        }
    }

    pthread_mutex_destroy(&pipeline->mutex);
    pthread_cond_destroy(&pipeline->all_complete);

    free(pipeline);
}

/**
 * Get stage information
 */
int ios_pipeline_get_stage_info(ios_pipeline_t* pipeline, int stage_index,
                                  const char** command, ios_pipeline_stage_status_t* status,
                                  int* exit_code) {
    if (!pipeline || stage_index < 0 || stage_index >= pipeline->num_stages) {
        return -1;
    }

    ios_pipeline_stage_t* stage = &pipeline->stages[stage_index];

    if (command) {
        *command = stage->command;
    }

    if (status) {
        *status = atomic_load(&stage->status);
    }

    if (exit_code) {
        *exit_code = atomic_load(&stage->exit_code);
    }

    return 0;
}

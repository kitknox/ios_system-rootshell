#include "ios_trace.h"
/*
 * ios_shell_parser.m
 * Shell parsing for sequential, conditional, and command substitution execution
 */

#import <Foundation/Foundation.h>
#include "ios_shell_parser.h"
#include "ios_shell_words.h"
#include "ios_system.h"
#include "ios_buffered_pipe.h"
#include <stdlib.h>
#include <string.h>
#include <pthread.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>

// External declarations from ios_system.m
extern __thread FILE* thread_stdin;
extern __thread FILE* thread_stdout;
extern __thread FILE* thread_stderr;
extern void ios_setChildStreams(FILE* _stdin, FILE* _stdout, FILE* _stderr);
extern pid_t ios_fork(void);
extern void ios_waitpid(pid_t pid);
extern void ios_storeThreadId(pthread_t thread);
extern pid_t ios_currentPid(void);
extern void ios_setCurrentPid(pid_t pid);

// Consume the outer ios_fork() sentinel for this thread, mirroring what
// run_function/cleanup_function would do for an asynchronous dispatch:
// restore current_pid to the parent and clear the slot. No-op when no
// outer fork is active (sentinel != -1).
//
// Used by the synchronous-recursive wrappers ios_execute_sequential(),
// ios_execute_conditional(), and ios_pipeline_execute() — they fully
// consume their command synchronously, so by the time they return, the
// outer caller's ios_waitpid() should observe the slot as freed.
//
// Substitution (capture_command_output) does NOT use this — substitution
// is only an intermediate step inside ios_system, and post-substitution
// work may still need to dispatch under the outer pid. capture_command_output
// preserves the outer pid via save/restore of current_pid instead.
static inline void release_outer_fork_sentinel(void) {
    ios_storeThreadId(0);
}

#pragma mark - Helper Functions

/**
 * Trim leading and trailing whitespace from a string in place
 */
static char* trim_whitespace(char* str) {
    if (str == NULL) return NULL;

    // Trim leading
    while (*str == ' ' || *str == '\t') str++;

    if (*str == '\0') return str;

    // Trim trailing
    char* end = str + strlen(str) - 1;
    while (end > str && (*end == ' ' || *end == '\t')) {
        *end = '\0';
        end--;
    }

    return str;
}

/**
 * Find matching closing parenthesis for $(, handling nesting
 */
static char* find_matching_paren(const char* start) {
    if (start == NULL) return NULL;

    int depth = 1;
    char quote = 0;
    while (*start) {
        char ch = *start;
        if (!ios_shell_step(&start, &quote, NULL)) continue;
        if (ch == '`') {
            char *end = ios_shell_find(start, "`");
            if (!end) return NULL;
            start = end + 1;
            continue;
        }
        if (ch == '(') depth++;
        if (ch == ')' && --depth == 0) return (char *)start - 1;
    }
    return NULL;
}

// List operators inside a substitution belong to the nested dispatch.
char *ios_find_list_operator(const char *input, const char *token) {
    char quote = 0;
    size_t length = strlen(token);
    while (*input) {
        const char *start = input;
        if (!ios_shell_step(&input, &quote, NULL)) continue;
        if (!strncmp(start, token, length)) return (char *)start;
        if (*start == '`' || (*start == '$' && *input == '(')) {
            char *end = *start == '`' ? ios_shell_find(input, "`") : find_matching_paren(input + 1);
            if (!end) return NULL;
            input = end + 1;
        }
    }
    return NULL;
}

/**
 * Replace a range in a string with new content
 * Returns newly allocated string
 */
static char* string_replace_range(const char* original,
                                   const char* range_start,
                                   const char* range_end,
                                   const char* replacement) {
    if (original == NULL || range_start == NULL || range_end == NULL) {
        return original ? strdup(original) : NULL;
    }

    size_t prefix_len = range_start - original;
    size_t suffix_len = strlen(range_end);
    // Substitution results are data. Retain unquoted field splitting, but
    // never rescan filenames in the output as new operators or substitutions.
    size_t replacement_len = replacement ? strlen(replacement) : 0;
    char *result = malloc(prefix_len + 2 * replacement_len + suffix_len + 1);
    if (!result) return NULL;
    memcpy(result, original, prefix_len);
    char *out = result + prefix_len;
    for (size_t i = 0; i < replacement_len; i++) {
        char c = replacement[i];
        // The argv parser uses spaces for unquoted field boundaries.
        if (c == '\n' || c == '\t') c = ' ';
        if (strchr("\\'\";&|<>$`()~*?[", c)) *out++ = '\\';
        *out++ = c;
    }
    strcpy(out, range_end);
    return result;
}

#pragma mark - Command Output Capture

// Match rootshell's ShellCommandCapture. Share the byte budget across all
// substitutions in one expansion, including nested synchronous dispatches.
enum { captureLimit = 4 * 1024 * 1024 };
typedef struct {
    size_t remaining;
    unsigned depth;
    int error;
} capture_budget_t;
static __thread capture_budget_t *activeBudget;

typedef struct {
    int fd;
    size_t limit, length;
    char *bytes;
    int error;
} capture_reader_t;

static void *drain_capture(void *context) {
    capture_reader_t *reader = context;
    size_t capacity = 0;
    char chunk[16384];
    for (;;) {
        ssize_t count = read(reader->fd, chunk, sizeof(chunk));
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) {
            if (count < 0) reader->error = errno;
            break;
        }
        if ((size_t)count > reader->limit - reader->length) {
            reader->error = EFBIG;
            break;
        }
        if (reader->length + count > capacity) {
            capacity = MIN(reader->limit, MAX(capacity * 2, sizeof(chunk)));
            char *bytes = realloc(reader->bytes, capacity + 1);
            if (!bytes) {
                reader->error = ENOMEM;
                break;
            }
            reader->bytes = bytes;
        }
        memcpy(reader->bytes + reader->length, chunk, count);
        reader->length += count;
    }
    // Early close wakes a blocked writer with EPIPE, including on overflow.
    close(reader->fd);
    return NULL;
}

/**
 * Capture stdout from executing a command (for substitution)
 * Note: Mutex is already unlocked by ios_system.m before calling
 */
static char* capture_command_output(const char* command) {
    if (command == NULL || strlen(command) == 0) {
        return strdup("");
    }

    if (activeBudget->depth >= IOS_SUBSTITUTION_MAX_DEPTH) {
        errno = ELOOP;
        return NULL;
    }

    // Save current_pid so we can restore it after our synchronous ios_fork+
    // ios_system+ios_waitpid sequence below. Without restoration, the outer
    // ios_system's subsequent dispatch (pthread_create) would inherit the
    // already-released inner pid as params->pid — and any further sentinel
    // bookkeeping for the post-substitution work would land on the wrong
    // slot, causing the outer caller's ios_waitpid to either hang on a stale
    // -1 sentinel, or — worse — return prematurely while async work is still
    // running. We deliberately do NOT release the outer sentinel here:
    // substitution is intermediate; the post-substitution work in ios_system
    // still needs the outer pid to be in flight so the wrapping caller's
    // ios_waitpid blocks correctly.
    pid_t saved_outer_pid = ios_currentPid();

    IOS_TRACE(@"[ios_shell_parser] Capturing output of: %s", command);

    int pipefd[2];
    if (pipe(pipefd) != 0) return NULL;
    FILE *write_stream = fcntl(pipefd[1], F_SETNOSIGPIPE, 1) == 0 ? fdopen(pipefd[1], "w") : NULL;
    if (!write_stream) {
        int error = errno;
        close(pipefd[0]);
        close(pipefd[1]);
        errno = error;
        return NULL;
    }

    pid_t pid = ios_fork();
    if (pid < 0) {
        int error = errno;
        close(pipefd[0]);
        fclose(write_stream);
        errno = error;
        return NULL;
    }
    capture_reader_t reader = { .fd = pipefd[0], .limit = activeBudget->remaining };
    pthread_t drain;
    int error = pthread_create(&drain, NULL, drain_capture, &reader);
    if (error) {
        ios_storeThreadId(0);
        close(reader.fd);
        fclose(write_stream);
        errno = error;
        return NULL;
    }

    // Borrow the capture stream for the entire command, including pipelines
    // and parse failures. This function owns the only close.
    FILE *saved_stdout = thread_stdout;
    thread_stdout = write_stream;

    activeBudget->depth++;
    int status = ios_run_synchronously(command);
    ios_waitpid(pid);
    activeBudget->depth--;

    // Restore the outer pid so the post-substitution work in the calling
    // ios_system continues to dispatch under the wrapping caller's pid.
    // ios_fork above advanced current_pid to a fresh inner pid; ios_waitpid
    // doesn't restore it (the cleanup runs on the worker thread's TLS, not
    // ours). Without this, params->pid for any subsequent pthread_create in
    // the outer ios_system would land on the released inner slot.
    ios_setCurrentPid(saved_outer_pid);

    thread_stdout = saved_stdout;
    fclose(write_stream);

    pthread_join(drain, NULL);
    // Ordinary nonzero statuses can still supply output. An interrupted
    // substitution must never hand partial output to its caller.
    if (status == 130 || ios_sessionCancelRequested()) {
        free(reader.bytes);
        errno = ECANCELED;
        return NULL;
    }
    if (activeBudget->error || reader.error || reader.length > activeBudget->remaining) {
        free(reader.bytes);
        errno = activeBudget->error ?: reader.error ?: EFBIG;
        return NULL;
    }
    activeBudget->remaining -= reader.length;
    size_t total = reader.length;
    char *buffer = reader.bytes;
    if (!buffer) return strdup("");
    buffer[total] = '\0';

    // Strip trailing newlines (standard shell behavior)
    while (total > 0 && (buffer[total-1] == '\n' || buffer[total-1] == '\r')) {
        buffer[--total] = '\0';
    }

    IOS_TRACE(@"[ios_shell_parser] Captured %zu bytes", total);

    return buffer;
}

#pragma mark - Command Substitution

char* ios_expand_substitutions(const char* input) {
    if (input == NULL) return NULL;

    // Quick check: any substitution markers?
    if (strstr(input, "$(") == NULL && strchr(input, '`') == NULL) {
        return (char*)input;  // No substitutions
    }

    capture_budget_t budget = { .remaining = captureLimit };
    bool owner = !activeBudget;
    if (owner) activeBudget = &budget;
    char *result = (char *)input;

    // Select the first outer substitution. Its command goes through normal
    // list selection before any nested substitution is expanded.
    for (;;) {
        char *dollar = ios_shell_find(result, "$(");
        char *tick = ios_shell_find(result, "`");
        if (!dollar && !tick) break;
        bool parens = dollar && (!tick || dollar < tick);
        char *start = parens ? dollar : tick;
        char *inner = start + (parens ? 2 : 1);
        char *end = parens ? find_matching_paren(inner) : ios_shell_find(inner, "`");
        if (!end) break;
        char *command = strndup(inner, end - inner);
        char *output = command ? capture_command_output(command) : NULL;
        char *next = output ? string_replace_range(result, start, end + 1, output) : NULL;
        int error = errno;
        free(command);
        free(output);
        if (result != input) free(result);
        result = next;
        if (!result) {
            errno = activeBudget->error = error ?: ENOMEM;
            break;
        }
    }
    if (owner) {
        activeBudget = NULL;
        if (!result) {
            if (budget.error == ELOOP)
                fprintf(thread_stderr, "ios_system: command substitution nesting exceeds %d levels\n",
                        IOS_SUBSTITUTION_MAX_DEPTH);
            else if (budget.error == EFBIG)
                fprintf(thread_stderr, "ios_system: command substitution exceeded 4 MiB\n");
            else if (budget.error != ECANCELED)
                fprintf(thread_stderr, "ios_system: command substitution failed: %s\n", strerror(budget.error));
            errno = budget.error;
        }
    }
    return result;
}

#pragma mark - Sequential Execution (;)

/**
 * Parse command string into segments separated by semicolons
 */
static char** parse_semicolons(const char* input, int* count) {
    *count = 0;
    if (input == NULL || strlen(input) == 0) return NULL;

    // Count semicolons to allocate array
    char* temp = strdup(input);
    if (temp == NULL) return NULL;

    int max_segments = 1;
    char* ptr = temp;
    while ((ptr = ios_find_list_operator(ptr, ";")) != NULL) {
        max_segments++;
        ptr++;
    }
    free(temp);

    char** segments = calloc(max_segments + 1, sizeof(char*));
    if (segments == NULL) return NULL;

    temp = strdup(input);
    if (temp == NULL) {
        free(segments);
        return NULL;
    }

    char* segment_start = temp;
    int segment_count = 0;

    while (true) {
        char* semicolon = ios_find_list_operator(segment_start, ";");

        if (semicolon != NULL) {
            *semicolon = '\0';  // Terminate segment
        }

        // Trim and save segment if non-empty
        char* trimmed = trim_whitespace(segment_start);
        if (strlen(trimmed) > 0) {
            segments[segment_count++] = strdup(trimmed);
        }

        if (semicolon == NULL) break;  // No more segments

        segment_start = semicolon + 1;
    }

    free(temp);
    *count = segment_count;
    return segments;
}

int ios_execute_sequential(const char* command) {
    release_outer_fork_sentinel();

    IOS_TRACE(@"[ios_shell_parser] Sequential execution: %s", command);

    int count = 0;
    char** segments = parse_semicolons(command, &count);

    if (segments == NULL || count == 0) {
        return 0;
    }

    int last_result = 0;

    for (int i = 0; i < count; i++) {
        if (ios_sessionCancelRequested()) { last_result = 130; break; }
        if (segments[i] == NULL || strlen(segments[i]) == 0) continue;

        IOS_TRACE(@"[ios_shell_parser] Executing segment %d/%d: %s", i+1, count, segments[i]);

        // Note: Mutex is unlocked by ios_system.m before calling this function
        pid_t pid = ios_fork();
        if (pid < 0) {
            if (activeBudget) activeBudget->error = errno;
            else fprintf(thread_stderr, "ios_system: cannot reserve pid: %s\n", strerror(errno));
            last_result = 1;
            break;
        }
        last_result = ios_system(segments[i]);
        ios_waitpid(pid);

        if (activeBudget && activeBudget->error) break;
    }

    // Cleanup
    for (int i = 0; i < count; i++) {
        free(segments[i]);
    }
    free(segments);

    return last_result;
}

#pragma mark - Conditional Execution (&& and ||)

/**
 * Parse command into linked list with && and || operators
 */
static ios_cmd_node_t* parse_conditionals(const char* input) {
    if (input == NULL || strlen(input) == 0) return NULL;

    char* temp = strdup(input);
    if (temp == NULL) return NULL;

    ios_cmd_node_t* head = NULL;
    ios_cmd_node_t* tail = NULL;

    char* segment_start = temp;

    while (true) {
        // Find next && or ||
        char* and_pos = ios_find_list_operator(segment_start, "&&");
        char* or_pos = ios_find_list_operator(segment_start, "||");

        char* next_op = NULL;
        ios_shell_operator_t op_type = IOS_OP_NONE;
        int op_len = 0;

        if (and_pos != NULL && (or_pos == NULL || and_pos < or_pos)) {
            next_op = and_pos;
            op_type = IOS_OP_AND;
            op_len = 2;
        } else if (or_pos != NULL) {
            next_op = or_pos;
            op_type = IOS_OP_OR;
            op_len = 2;
        }

        // Create node for current segment
        if (next_op != NULL) {
            *next_op = '\0';  // Terminate segment
        }

        char* trimmed = trim_whitespace(segment_start);
        if (strlen(trimmed) > 0) {
            ios_cmd_node_t* node = calloc(1, sizeof(ios_cmd_node_t));
            if (node != NULL) {
                node->command = strdup(trimmed);
                node->next = NULL;
                node->next_op = op_type;

                if (tail == NULL) {
                    head = tail = node;
                } else {
                    tail->next = node;
                    tail = node;
                }
            }
        }

        if (next_op == NULL) break;  // No more operators

        segment_start = next_op + op_len;
    }

    free(temp);
    return head;
}

void ios_free_cmd_nodes(ios_cmd_node_t* head) {
    while (head != NULL) {
        ios_cmd_node_t* next = head->next;
        free(head->command);
        free(head);
        head = next;
    }
}

int ios_execute_conditional(const char* command) {
    release_outer_fork_sentinel();

    IOS_TRACE(@"[ios_shell_parser] Conditional execution: %s", command);

    ios_cmd_node_t* nodes = parse_conditionals(command);
    if (nodes == NULL) return 0;

    int result = 0;

    ios_shell_operator_t previous = IOS_OP_NONE;
    for (ios_cmd_node_t* node = nodes; node != NULL; node = node->next) {
        if (ios_sessionCancelRequested()) { result = 130; break; }
        // && and || have equal precedence. Skipping one operand preserves
        // the last status, but the following operator still takes effect.
        ios_shell_operator_t op = previous;
        previous = node->next_op;
        if ((op == IOS_OP_AND && result != 0) || (op == IOS_OP_OR && result == 0)) continue;
        if (node->command == NULL || strlen(node->command) == 0) continue;

        IOS_TRACE(@"[ios_shell_parser] Executing: %s (next_op=%d)",
              node->command, node->next_op);

        // Note: Mutex is unlocked by ios_system.m before calling this function
        pid_t pid = ios_fork();
        if (pid < 0) {
            if (activeBudget) activeBudget->error = errno;
            else fprintf(thread_stderr, "ios_system: cannot reserve pid: %s\n", strerror(errno));
            result = 1;
            break;
        }
        result = ios_system(node->command);
        ios_waitpid(pid);
        if (activeBudget && activeBudget->error) break;

        if (ios_sessionCancelRequested()) { result = 130; break; }
    }

    ios_free_cmd_nodes(nodes);
    return result;
}

#pragma mark - Operator Detection

void ios_check_shell_operators(const char* command,
                                bool* has_semicolon,
                                bool* has_and,
                                bool* has_or) {
    if (has_semicolon) *has_semicolon = (ios_find_list_operator(command, ";") != NULL);
    if (has_and) *has_and = (ios_find_list_operator(command, "&&") != NULL);
    if (has_or) *has_or = (ios_find_list_operator(command, "||") != NULL);
}

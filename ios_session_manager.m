/*
 * ios_session_manager.c
 * Thread-safe session management implementation
 */

#include "ios_session_manager.h"
#include "ios_env_manager.h"
#include "ios_async.h"
#include <stdlib.h>
#include <string.h>
#include <assert.h>
#include <unistd.h>
#include <limits.h>  // For NAME_MAX
#include <stdatomic.h>
#include <fcntl.h>
#include <errno.h>
#import <Foundation/Foundation.h>

// Hash table implementation for concurrent session storage
#define SESSION_HASH_TABLE_SIZE 256  // Power of 2 for fast modulo

typedef struct _session_entry {
    const void* session_id;              // Key
    sessionParameters* session;          // Value
    struct _session_entry* next;         // Chaining for collision resolution
} session_entry_t;

typedef struct _session_hash_table {
    session_entry_t* buckets[SESSION_HASH_TABLE_SIZE];
    pthread_rwlock_t bucket_locks[SESSION_HASH_TABLE_SIZE];  // Per-bucket locks for scalability
    _Atomic(int) total_sessions;
    _Atomic(int) total_refs;
    bool initialized;
    pthread_mutex_t init_mutex;
} session_hash_table_t;

// Global session storage
static session_hash_table_t g_session_table = {.initialized = false};

// Session reference structure (opaque to callers)
struct _ios_session_ref {
    sessionParameters* session;
    const void* session_id;
};

// Hash function for session IDs (pointer addresses)
static inline size_t hash_session_id(const void* session_id) {
    uintptr_t addr = (uintptr_t)session_id;
    // Simple but effective hash: mix high and low bits
    return (addr ^ (addr >> 16)) & (SESSION_HASH_TABLE_SIZE - 1);
}

// Forward declarations
static void session_table_init(void);
static void session_table_cleanup(void);

/**
 * Initialize the session manager subsystem
 */
void ios_session_manager_init(void) {
    static pthread_once_t init_once = PTHREAD_ONCE_INIT;
    pthread_once(&init_once, session_table_init);
}

/**
 * Internal: Initialize session hash table (called once)
 */
static void session_table_init(void) {
    if (g_session_table.initialized) {
        return;
    }

    // Initialize environment manager first
    ios_env_manager_init();

    pthread_mutex_init(&g_session_table.init_mutex, NULL);

    // Initialize all buckets and per-bucket locks
    for (int i = 0; i < SESSION_HASH_TABLE_SIZE; i++) {
        g_session_table.buckets[i] = NULL;

        pthread_rwlockattr_t attr;
        pthread_rwlockattr_init(&attr);
        // Note: pthread_rwlockattr_setkind_np is Linux-specific, not needed on macOS/iOS
        pthread_rwlock_init(&g_session_table.bucket_locks[i], &attr);
        pthread_rwlockattr_destroy(&attr);
    }

    atomic_init(&g_session_table.total_sessions, 0);
    atomic_init(&g_session_table.total_refs, 0);
    g_session_table.initialized = true;
}

/**
 * Shutdown the session manager
 */
void ios_session_manager_shutdown(void) {
    if (!g_session_table.initialized) {
        return;
    }

    pthread_mutex_lock(&g_session_table.init_mutex);

    if (!g_session_table.initialized) {
        pthread_mutex_unlock(&g_session_table.init_mutex);
        return;
    }

    // Wait for all references to be released (with timeout)
    int wait_iterations = 0;
    while (atomic_load(&g_session_table.total_refs) > 0 && wait_iterations < 1000) {
        pthread_mutex_unlock(&g_session_table.init_mutex);
        usleep(10000);  // 10ms
        pthread_mutex_lock(&g_session_table.init_mutex);
        wait_iterations++;
    }

    if (atomic_load(&g_session_table.total_refs) > 0) {
        NSLog(@"[ios_session_manager] Warning: Shutdown with %d outstanding references",
              (int)atomic_load(&g_session_table.total_refs));
    }

    // Destroy all sessions and cleanup hash table
    for (int i = 0; i < SESSION_HASH_TABLE_SIZE; i++) {
        pthread_rwlock_wrlock(&g_session_table.bucket_locks[i]);

        session_entry_t* entry = g_session_table.buckets[i];
        while (entry != NULL) {
            session_entry_t* next = entry->next;

            // Cleanup session
            if (entry->session) {
                ios_session_cleanup_params(entry->session);
                pthread_rwlock_destroy(&entry->session->rwlock);
                free(entry->session);
            }
            free(entry);

            entry = next;
        }

        g_session_table.buckets[i] = NULL;
        pthread_rwlock_unlock(&g_session_table.bucket_locks[i]);
        pthread_rwlock_destroy(&g_session_table.bucket_locks[i]);
    }

    atomic_store(&g_session_table.total_sessions, 0);
    atomic_store(&g_session_table.total_refs, 0);
    g_session_table.initialized = false;

    pthread_mutex_unlock(&g_session_table.init_mutex);
    pthread_mutex_destroy(&g_session_table.init_mutex);
}

/**
 * Internal: Lookup session in hash table (caller must hold bucket lock)
 */
static session_entry_t* session_table_lookup_locked(const void* session_id, size_t bucket_idx) {
    session_entry_t* entry = g_session_table.buckets[bucket_idx];
    while (entry != NULL) {
        if (entry->session_id == session_id) {
            return entry;
        }
        entry = entry->next;
    }
    return NULL;
}

/**
 * Internal: Insert new session into hash table (caller must hold write lock)
 */
static session_entry_t* session_table_insert_locked(const void* session_id, size_t bucket_idx) {
    session_entry_t* new_entry = malloc(sizeof(session_entry_t));
    if (!new_entry) {
        return NULL;
    }

    // Allocate and initialize session
    sessionParameters* new_session = malloc(sizeof(sessionParameters));
    if (!new_session) {
        free(new_entry);
        return NULL;
    }

    ios_session_init_params(new_session);

    // Initialize thread-safety fields
    pthread_rwlock_init(&new_session->rwlock, NULL);
    atomic_init(&new_session->ref_count, 0);
    atomic_init(&new_session->is_destroying, false);

    // Setup entry
    new_entry->session_id = session_id;
    new_entry->session = new_session;
    new_entry->next = g_session_table.buckets[bucket_idx];

    // Insert at head
    g_session_table.buckets[bucket_idx] = new_entry;
    atomic_fetch_add(&g_session_table.total_sessions, 1);

    return new_entry;
}

/**
 * Get or create a session for the given session ID
 */
ios_session_ref_t* ios_session_get_or_create(const void* sessionId) {
    ios_session_manager_init();

    size_t bucket_idx = hash_session_id(sessionId);
    session_entry_t* entry = NULL;

    // Try read lock first (fast path for existing sessions)
    pthread_rwlock_rdlock(&g_session_table.bucket_locks[bucket_idx]);
    entry = session_table_lookup_locked(sessionId, bucket_idx);

    if (entry != NULL && !atomic_load(&entry->session->is_destroying)) {
        // Session exists and not being destroyed - acquire reference
        atomic_fetch_add(&entry->session->ref_count, 1);
        atomic_fetch_add(&g_session_table.total_refs, 1);
        pthread_rwlock_unlock(&g_session_table.bucket_locks[bucket_idx]);

        // Create and return reference
        ios_session_ref_t* ref = malloc(sizeof(ios_session_ref_t));
        ref->session = entry->session;
        ref->session_id = sessionId;
        return ref;
    }
    pthread_rwlock_unlock(&g_session_table.bucket_locks[bucket_idx]);

    // Session doesn't exist - need write lock to create
    pthread_rwlock_wrlock(&g_session_table.bucket_locks[bucket_idx]);

    // Double-check after acquiring write lock (another thread may have created it)
    entry = session_table_lookup_locked(sessionId, bucket_idx);
    if (entry != NULL && !atomic_load(&entry->session->is_destroying)) {
        // Another thread created it
        atomic_fetch_add(&entry->session->ref_count, 1);
        atomic_fetch_add(&g_session_table.total_refs, 1);
        pthread_rwlock_unlock(&g_session_table.bucket_locks[bucket_idx]);

        ios_session_ref_t* ref = malloc(sizeof(ios_session_ref_t));
        ref->session = entry->session;
        ref->session_id = sessionId;
        return ref;
    }

    // Create new session
    entry = session_table_insert_locked(sessionId, bucket_idx);
    if (!entry) {
        pthread_rwlock_unlock(&g_session_table.bucket_locks[bucket_idx]);
        // NSLog(@"[ios_session_manager] Error: Failed to allocate session");
        return NULL;
    }

    // Acquire initial reference
    atomic_fetch_add(&entry->session->ref_count, 1);
    atomic_fetch_add(&g_session_table.total_refs, 1);
    pthread_rwlock_unlock(&g_session_table.bucket_locks[bucket_idx]);

    // Create and return reference
    ios_session_ref_t* ref = malloc(sizeof(ios_session_ref_t));
    ref->session = entry->session;
    ref->session_id = sessionId;
    return ref;
}

/**
 * Get existing session without creating new one
 */
ios_session_ref_t* ios_session_get(const void* sessionId) {
    ios_session_manager_init();

    size_t bucket_idx = hash_session_id(sessionId);

    pthread_rwlock_rdlock(&g_session_table.bucket_locks[bucket_idx]);
    session_entry_t* entry = session_table_lookup_locked(sessionId, bucket_idx);

    if (entry == NULL || atomic_load(&entry->session->is_destroying)) {
        pthread_rwlock_unlock(&g_session_table.bucket_locks[bucket_idx]);
        return NULL;
    }

    // Acquire reference
    atomic_fetch_add(&entry->session->ref_count, 1);
    atomic_fetch_add(&g_session_table.total_refs, 1);
    pthread_rwlock_unlock(&g_session_table.bucket_locks[bucket_idx]);

    ios_session_ref_t* ref = malloc(sizeof(ios_session_ref_t));
    ref->session = entry->session;
    ref->session_id = sessionId;
    return ref;
}

// The bucket writer owns both the last-reference decision and unlink.
// A replacement with the same key may already be at the head of the bucket.
static void remove_if_unused_locked(size_t bucket, sessionParameters *session) {
    if (!atomic_load(&session->is_destroying) || atomic_load(&session->ref_count) != 0) return;
    session_entry_t **link = &g_session_table.buckets[bucket];
    while (*link && (*link)->session != session) link = &(*link)->next;
    assert(*link);
    session_entry_t *entry = *link;
    *link = entry->next;
    ios_session_cleanup_params(session);
    pthread_rwlock_destroy(&session->rwlock);
    free(session);
    free(entry);
    atomic_fetch_sub(&g_session_table.total_sessions, 1);
}

void ios_session_release(ios_session_ref_t* ref) {
    if (!ref) return;
    size_t bucket = hash_session_id(ref->session_id);
    sessionParameters *session = ref->session;
    free(ref);

    pthread_rwlock_wrlock(&g_session_table.bucket_locks[bucket]);
    int previous = atomic_fetch_sub(&session->ref_count, 1);
    assert(previous > 0);
    if (previous == 1) remove_if_unused_locked(bucket, session);
    pthread_rwlock_unlock(&g_session_table.bucket_locks[bucket]);
    atomic_fetch_sub(&g_session_table.total_refs, 1);
}

/**
 * Get the sessionParameters pointer from a session reference
 */
sessionParameters* ios_session_get_params(ios_session_ref_t* ref) {
    assert(ref != NULL);
    return ref->session;
}

/**
 * Session locking functions
 */
void ios_session_read_lock(sessionParameters* session) {
    pthread_rwlock_rdlock(&session->rwlock);
}

void ios_session_read_unlock(sessionParameters* session) {
    pthread_rwlock_unlock(&session->rwlock);
}

void ios_session_write_lock(sessionParameters* session) {
    pthread_rwlock_wrlock(&session->rwlock);
}

void ios_session_write_unlock(sessionParameters* session) {
    pthread_rwlock_unlock(&session->rwlock);
}

/**
 * Delete a session by ID
 */
bool ios_session_delete(const void* sessionId) {
    ios_session_manager_init();
    size_t bucket = hash_session_id(sessionId);
    pthread_rwlock_wrlock(&g_session_table.bucket_locks[bucket]);
    session_entry_t *entry = session_table_lookup_locked(sessionId, bucket);
    bool found = entry != NULL;
    if (found) {
        atomic_store(&entry->session->is_destroying, true);
        remove_if_unused_locked(bucket, entry->session);
    }
    pthread_rwlock_unlock(&g_session_table.bucket_locks[bucket]);
    return found;
}

/**
 * Get session manager statistics
 */
void ios_session_get_stats(int* total_sessions, int* total_refs) {
    if (total_sessions) {
        *total_sessions = atomic_load(&g_session_table.total_sessions);
    }
    if (total_refs) {
        *total_refs = atomic_load(&g_session_table.total_refs);
    }
}

__thread ios_cancel_scope_t *ios_current_cancel;
static pthread_mutex_t cancel_lock = PTHREAD_MUTEX_INITIALIZER;

static bool init_cancel(ios_cancel_scope_t *scope) {
    atomic_init(&scope->requested, false);
    atomic_init(&scope->refs, 1);
    scope->next = NULL;
    scope->async_command = NULL;
    scope->read_fd = scope->write_fd = -1;
    int fds[2];
    if (pipe(fds) != 0) return false;
    if (fcntl(fds[0], F_SETFL, O_NONBLOCK) < 0 ||
        fcntl(fds[1], F_SETFL, O_NONBLOCK) < 0) {
        close(fds[0]);
        close(fds[1]);
        return false;
    }
    scope->read_fd = fds[0];
    scope->write_fd = fds[1];
    return true;
}

ios_cancel_scope_t *ios_cancel_capture(void) {
    if (ios_current_cancel) atomic_fetch_add(&ios_current_cancel->refs, 1);
    return ios_current_cancel;
}

void ios_cancel_release(ios_cancel_scope_t *scope) {
    if (!scope || atomic_fetch_sub(&scope->refs, 1) != 1) return;
    close(scope->read_fd);
    close(scope->write_fd);
    ios_command_t *command = scope->async_command;
    free(scope);
    if (command) ios_command_release(command);
}

static void clear_cancel_locked(sessionParameters *session) {
    if (atomic_exchange(&session->cancel.requested, false) && session->cancel.read_fd >= 0) {
        char buffer[32];
        while (read(session->cancel.read_fd, buffer, sizeof(buffer)) < 0 && errno == EINTR) {}
    }
}

// A submission snapshots the global sequence without creating a session.
// Only a later cancellation of this particular session affects the command.
static _Atomic(uint64_t) cancel_generation;
uint64_t ios_cancel_generation(void) {
    return atomic_load(&cancel_generation);
}

ios_cancel_scope_t *ios_session_begin_async(sessionParameters *session, uint64_t submitted) {
    ios_cancel_scope_t *scope = malloc(sizeof(*scope));
    if (!scope || !init_cancel(scope)) {
        free(scope);
        return NULL;
    }
    pthread_mutex_lock(&cancel_lock);
    // Existing workers retain their own wake bytes, even after a new launch.
    if (submitted < session->last_cancel) ios_cancel_request(scope);
    else clear_cancel_locked(session);
    scope->next = session->cancel.next;
    session->cancel.next = scope;
    pthread_mutex_unlock(&cancel_lock);
    return scope;
}

void ios_session_end_async(sessionParameters *session, ios_cancel_scope_t *scope) {
    pthread_mutex_lock(&cancel_lock);
    ios_cancel_scope_t **link = &session->cancel.next;
    while (*link != scope) link = &(*link)->next;
    *link = scope->next;
    pthread_mutex_unlock(&cancel_lock);
    ios_cancel_release(scope);
}

/**
 * Initialize session parameters with default values
 */
void ios_session_record_stream(sessionParameters *session, int index, FILE *stream) {
    int fd = stream ? fileno(stream) : -1;
    struct stat info;
    atomic_store(&session->streams[index].valid, false);
    atomic_store(&session->streams[index].fd, fd);
    if (fd >= 0 && fstat(fd, &info) == 0) {
        atomic_store(&session->streams[index].device, info.st_dev);
        atomic_store(&session->streams[index].inode, info.st_ino);
        atomic_store(&session->streams[index].valid, true);
    }
}

void ios_session_init_params(sessionParameters* sp) {

    for (int i = 0; i < 3; i++) {
        atomic_init(&sp->streams[i].fd, -1);
        atomic_init(&sp->streams[i].device, 0);
        atomic_init(&sp->streams[i].inode, 0);
        atomic_init(&sp->streams[i].valid, false);
    }
    atomic_init(&sp->tty_fd, STDIN_FILENO);
    ios_session_record_stream(sp, 0, stdin);
    ios_session_record_stream(sp, 1, stdout);
    ios_session_record_stream(sp, 2, stderr);
    sp->environment = ios_env_defaults();
    sp->aliases = (__bridge_retained void *)[NSMutableDictionary new];
    sp->isMainThread = true;
    sp->current_command_root_thread = 0;
    sp->mainThreadId = 0;
    sp->stdin = stdin;
    sp->stdout = stdout;
    sp->stderr = stderr;
    sp->tty = stdin;  // Match original behavior
    sp->context = NULL;
    sp->global_errno = 0;

    // Allocate command name array (10 slots initially)
    sp->numCommandsAllocated = 10;
    sp->numCommand = 0;
    sp->commandName = malloc(sizeof(char*) * sp->numCommandsAllocated);
    if (sp->commandName != NULL) {
        for (int i = 0; i < sp->numCommandsAllocated; i++) {
            sp->commandName[i] = malloc(sizeof(char) * NAME_MAX);
            if (sp->commandName[i] != NULL) {
                sp->commandName[i][0] = '\0';
            }
        }
    }

    strcpy(sp->columns, "80");
    strcpy(sp->lines, "80");  // Match original (was "80" not "25")
    sp->activePager = false;
    atomic_init(&sp->deferred_cleanups, 0);
    sp->last_cancel = 0;
    init_cancel(&sp->cancel);

    // Capture the host directory before the first command starts. A session
    // created later must never inherit another command's temporary cwd.
    static NSString *currentPath;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        currentPath = NSFileManager.defaultManager.currentDirectoryPath ?: NSHomeDirectory();
    });
    strncpy(sp->currentDir, [currentPath UTF8String], MAXPATHLEN - 1);
    sp->currentDir[MAXPATHLEN - 1] = '\0';
    strncpy(sp->previousDirectory, sp->currentDir, MAXPATHLEN);
    strcpy(sp->localMiniRoot, "");
    ios_env_set_session_value(&sp->environment, "PWD", sp->currentDir);
    ios_env_set_session_value(&sp->environment, "COLUMNS", sp->columns);
    ios_env_set_session_value(&sp->environment, "LINES", sp->lines);
    ios_env_set_session_value(&sp->environment, "ROWS", sp->lines);
}

/**
 * Cleanup session parameters
 */
void ios_session_cleanup_params(sessionParameters* sp) {
    ios_env_release(sp->environment);
    if (sp->aliases) CFRelease(sp->aliases);
    // Free command name array if allocated
    if (sp->commandName != NULL) {
        for (int i = 0; i < sp->numCommandsAllocated; i++) {
            if (sp->commandName[i] != NULL) {
                free(sp->commandName[i]);
            }
        }
        free(sp->commandName);
        sp->commandName = NULL;
    }

    // ios_setStreams and ios_settty borrow caller-owned streams. The
    // caller may have already closed them or supplied one FILE twice.

    if (sp->cancel.read_fd >= 0) close(sp->cancel.read_fd);
    if (sp->cancel.write_fd >= 0) close(sp->cancel.write_fd);
}

void ios_cancel_request(ios_cancel_scope_t *scope) {
    if (atomic_exchange(&scope->requested, true) || scope->write_fd < 0) return;
    ssize_t written;
    do {
        written = write(scope->write_fd, "!", 1);
    } while (written < 0 && errno == EINTR);
}

int ios_session_request_cancel(sessionParameters* session) {
    if (!session) return -1;
    // Explicit session cancellation reaches every active command. A handle
    // timeout only signals that handle's own scope.
    pthread_mutex_lock(&cancel_lock);
    session->last_cancel = atomic_fetch_add(&cancel_generation, 1) + 1;
    for (ios_cancel_scope_t *s = &session->cancel; s; s = s->next)
        ios_cancel_request(s);
    pthread_mutex_unlock(&cancel_lock);
    return 0;
}

void ios_session_clear_cancel(sessionParameters* session) {
    if (!session) return;
    pthread_mutex_lock(&cancel_lock);
    clear_cancel_locked(session);
    pthread_mutex_unlock(&cancel_lock);
}

int ios_session_cancel_fd(sessionParameters* session) {
    if (session == NULL) {
        return -1;
    }
    return ios_current_cancel ? ios_current_cancel->read_fd : session->cancel.read_fd;
}

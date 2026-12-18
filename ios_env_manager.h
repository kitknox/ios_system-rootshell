/* Immutable session environments with thread-local command overrides. */
#ifndef IOS_ENV_MANAGER_H
#define IOS_ENV_MANAGER_H

#include <pthread.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ios_env ios_env_t;

// Snapshots and local scopes return an owned reference. ios_env_use consumes
// that reference, including NULL to resume the selected session's environment.
ios_env_t **ios_env_session_slot(void);
ios_env_t *ios_env_defaults(void);
// Update session metadata (cwd/terminal size), even from another tab's thread.
int ios_env_set_session_value(ios_env_t **target, const char *name, const char *value);
ios_env_t *ios_env_snapshot(void);
ios_env_t *ios_env_local(void);
void ios_env_release(ios_env_t *env);
int ios_env_use(ios_env_t *env);
int ios_env_replace(char *const envp[]);
void ios_env_allow_export(bool enabled);

/**
 * Initialize the environment manager subsystem
 * Must be called before any other environment manager functions
 * Thread-safe: Can be called multiple times (idempotent)
 */
void ios_env_manager_init(void);

/**
 * Shutdown the environment manager and cleanup all resources
 * Thread-safe: Can be called multiple times (idempotent)
 */
void ios_env_manager_shutdown(void);

/**
 * Compatibility helper for workers that inherit an existing local scope.
 * Otherwise start from the selected session. Ordinary threads attach lazily.
 */
void ios_env_init_thread(pthread_t parent_tid);

/**
 * Cleanup environment for current thread
 * Frees all environment variables and storage
 *
 * Called automatically at thread exit unless cleaned up earlier
 * Thread-safe: Each thread calls for itself
 */
void ios_env_cleanup_thread(void);

/**
 * Get environment variable value for current thread
 * Thread-safe read operation
 *
 * @param name Variable name
 * @return Variable value or NULL if not found
 *
 * The returned pointer is valid until the next environment update or scope change
 */
char* ios_env_getenv(const char* name);

/**
 * Set environment variable for current thread
 * Updates the command snapshot or, on the host, the selected session.
 *
 * @param name Variable name
 * @param value Variable value
 * @param overwrite If 0, don't overwrite existing variable
 * @return 0 on success, -1 on error (sets errno)
 */
int ios_env_setenv(const char* name, const char* value, int overwrite);

/**
 * Unset environment variable for current thread
 * Updates the command snapshot or, on the host, the selected session.
 *
 * @param name Variable name
 * @return 0 on success, -1 on error (sets errno)
 */
int ios_env_unsetenv(const char* name);

/**
 * Get entire environment array for current thread
 * Used for execve-style functions
 *
 * @return NULL-terminated array of "NAME=VALUE" strings
 *
 * The returned array is valid until any environment modification or thread exit
 * Do not modify or free the returned array
 */
char** ios_env_get_environ(void);

/**
 * Copy environment from one thread to another
 * Used when forking or creating child processes
 *
 * @param source_tid Source thread ID
 * @param dest_tid Destination thread ID
 * @return 0 on success, -1 on error
 */
int ios_env_copy_from_thread(pthread_t source_tid, pthread_t dest_tid);

/**
 * Get statistics about environment manager state
 * For debugging and monitoring
 *
 * @param total_threads Output: total number of threads with environments
 * @param total_vars Output: total number of environment variables across all threads
 */
void ios_env_get_stats(int* total_threads, int* total_vars);

#ifdef __cplusplus
}
#endif

#endif /* IOS_ENV_MANAGER_H */

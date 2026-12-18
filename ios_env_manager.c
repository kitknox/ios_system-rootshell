/*
 * Session environments and command snapshots. A published array is immutable.
 * The lock protects slot changes, references and the compatibility thread list.
 * No command holds it while executing or waiting for another command.
 */
#include "ios_env_manager.h"
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct ios_env {
    size_t references;
    size_t count;
    char *entries[];
};

typedef struct env_thread {
    pthread_t tid;
    ios_env_t *local;  // non-NULL only in a command or explicit scope
    ios_env_t *read;   // pins getenv/environ results across concurrent updates
    struct env_thread *next;
} env_thread_t;

static pthread_once_t once = PTHREAD_ONCE_INIT;
static pthread_key_t key;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static env_thread_t *threads;
static ios_env_t *defaults;
static __thread bool publish_to_session;
static __thread bool global_mode;

static ios_env_t *retain(ios_env_t *env) {
    if (env) env->references++;
    return env;
}

static void release(ios_env_t *env) {
    if (!env || --env->references) return;
    for (size_t i = 0; i < env->count; i++) free(env->entries[i]);
    free(env);
}

static ios_env_t *allocate(size_t count) {
    ios_env_t *env = calloc(1, sizeof(*env) + (count + 1) * sizeof(char *));
    if (env) env->references = 1;
    return env;
}

static ios_env_t *copy_array(char *const array[]) {
    size_t count = 0;
    while (array && array[count]) count++;
    ios_env_t *env = allocate(count);
    if (!env) return NULL;
    for (size_t i = 0; i < count; i++) {
        if (!(env->entries[i] = strdup(array[i]))) {
            release(env);
            return NULL;
        }
        env->count++;
    }
    return env;
}

static void detach(void *ptr) {
    env_thread_t *thread = ptr;
    pthread_mutex_lock(&lock);
    env_thread_t **p = &threads;
    while (*p != thread) p = &(*p)->next;
    *p = thread->next;
    release(thread->local);
    release(thread->read);
    pthread_mutex_unlock(&lock);
    free(thread);
}

static int key_error;
static void initialize(void) {
    extern char **environ;
    key_error = pthread_key_create(&key, detach);
    defaults = copy_array(environ);
}

void ios_env_manager_init(void) {
    pthread_once(&once, initialize);
}

static env_thread_t *current(void) {
    ios_env_manager_init();
    if (key_error) return NULL;
    env_thread_t *thread = pthread_getspecific(key);
    if (!thread) {
        thread = calloc(1, sizeof(*thread));
        if (!thread || pthread_setspecific(key, thread)) {
            free(thread);
            return NULL;
        }
        thread->tid = pthread_self();
        pthread_mutex_lock(&lock);
        thread->next = threads;
        threads = thread;
        pthread_mutex_unlock(&lock);
    }
    return thread;
}

void ios_env_cleanup_thread(void) {
    ios_env_manager_init();
    if (key_error) return;
    env_thread_t *thread = pthread_getspecific(key);
    if (thread) {
        pthread_setspecific(key, NULL);
        detach(thread);
    }
    publish_to_session = global_mode = false;
}

void ios_env_manager_shutdown(void) {
    // Other live threads still own their references until they exit.
    ios_env_cleanup_thread();
}

ios_env_t *ios_env_defaults(void) {
    ios_env_manager_init();
    pthread_mutex_lock(&lock);
    ios_env_t *result = retain(defaults);
    pthread_mutex_unlock(&lock);
    return result;
}

static ios_env_t **slot(env_thread_t *thread, bool session) {
    if (!session && thread->local && !global_mode) return &thread->local;
    ios_env_t **selected = ios_env_session_slot();
    return selected ? selected : &defaults;
}

ios_env_t *ios_env_snapshot(void) {
    env_thread_t *thread = current();
    if (!thread) return NULL;
    pthread_mutex_lock(&lock);
    ios_env_t *result = retain(*slot(thread, false));
    pthread_mutex_unlock(&lock);
    return result;
}

ios_env_t *ios_env_local(void) {
    env_thread_t *thread = current();
    if (!thread) return NULL;
    pthread_mutex_lock(&lock);
    ios_env_t *result = retain(thread->local);
    pthread_mutex_unlock(&lock);
    return result;
}

void ios_env_release(ios_env_t *env) {
    pthread_mutex_lock(&lock);
    release(env);
    pthread_mutex_unlock(&lock);
}

int ios_env_use(ios_env_t *env) {
    env_thread_t *thread = current();
    if (!thread) {
        ios_env_release(env);
        return -1;
    }
    pthread_mutex_lock(&lock);
    release(thread->local);
    thread->local = env;
    release(thread->read);
    thread->read = NULL;
    pthread_mutex_unlock(&lock);
    return 0;
}

int ios_env_replace(char *const envp[]) {
    ios_env_t *env = copy_array(envp);
    if (!env) return -1;
    return ios_env_use(env);
}

static size_t find(const ios_env_t *env, const char *name, size_t len) {
    for (size_t i = 0; i < env->count; i++) {
        const char *entry = env->entries[i];
        if (!strncmp(entry, name, len) && entry[len] == '=') return i;
    }
    return env->count;
}

static ios_env_t *pin(void) {
    env_thread_t *thread = current();
    if (!thread) return NULL;
    pthread_mutex_lock(&lock);
    ios_env_t *env = *slot(thread, false);
    if (env != thread->read) {
        release(thread->read);
        thread->read = retain(env);
    }
    pthread_mutex_unlock(&lock);
    return env;
}

char *ios_env_getenv(const char *name) {
    if (!name || !*name || strchr(name, '=')) return NULL;
    ios_env_t *env = pin();
    if (!env) return NULL;
    size_t len = strlen(name), i = find(env, name, len);
    return i < env->count ? env->entries[i] + len + 1 : NULL;
}

char **ios_env_get_environ(void) {
    static char *empty[] = { NULL };
    ios_env_t *env = pin();
    return env ? env->entries : empty;
}

// A NULL value removes a variable. Publish only after all allocations succeed.
static int change(const char *name, const char *value, int overwrite, ios_env_t **target) {
    if (!name || !*name || strchr(name, '=')) {
        errno = EINVAL;
        return -1;
    }
    env_thread_t *thread = current();
    if (!thread) return -1;
    pthread_mutex_lock(&lock);
    if (!target) target = slot(thread, false);
    ios_env_t *old = *target;
    if (!old) goto fail;
    size_t index = find(old, name, strlen(name));
    if ((index < old->count && (!overwrite ||
        (value && !strcmp(old->entries[index] + strlen(name) + 1, value)))) ||
        (index == old->count && !value)) {
        pthread_mutex_unlock(&lock);
        return 0;
    }
    ios_env_t *next = allocate(old->count + 1);
    if (!next) goto fail;
    for (size_t i = 0; i < old->count; i++) {
        if (i == index) continue;
        char *entry = strdup(old->entries[i]);
        if (!entry) goto fail_copy;
        next->entries[next->count++] = entry;
    }
    if (value) {
        char *entry;
        if (asprintf(&entry, "%s=%s", name, value) < 0) goto fail_copy;
        next->entries[next->count++] = entry;
    }
    *target = next;
    release(old);
    pthread_mutex_unlock(&lock);
    return 0;
fail_copy:
    release(next);
fail:
    pthread_mutex_unlock(&lock);
    errno = ENOMEM;
    return -1;
}

int ios_env_set_session_value(ios_env_t **target, const char *name, const char *value) {
    return change(name, value, 1, target);
}

int ios_env_setenv(const char *name, const char *value, int overwrite) {
    return change(name, value ? value : "", overwrite, NULL);
}

int ios_env_unsetenv(const char *name) {
    return change(name, NULL, 1, NULL);
}

void ios_env_allow_export(bool enabled) { publish_to_session = enabled; }
void makeGlobal(void) { global_mode = publish_to_session; }
void makeLocal(void) { global_mode = false; }

int ios_setenv_parent(const char *name, const char *value, int overwrite) {
    return change(name, value ? value : "", overwrite, publish_to_session ? ios_env_session_slot() : NULL);
}

int ios_unsetenv_parent(const char *name) {
    return change(name, NULL, 1, publish_to_session ? ios_env_session_slot() : NULL);
}

static env_thread_t *lookup(pthread_t tid) {
    for (env_thread_t *t = threads; t; t = t->next)
        if (t->tid == tid) return t;
    return NULL;
}

void ios_env_init_thread(pthread_t parent_tid) {
    env_thread_t *thread = current();
    if (!thread) return;
    pthread_mutex_lock(&lock);
    env_thread_t *parent = lookup(parent_tid);
    if (!thread->local)
        thread->local = retain(parent && parent->local ? parent->local : *slot(thread, true));
    pthread_mutex_unlock(&lock);
}

int ios_env_copy_from_thread(pthread_t src, pthread_t dst) {
    pthread_mutex_lock(&lock);
    env_thread_t *source = lookup(src), *target = lookup(dst);
    if (!source || !target || !source->local) {
        pthread_mutex_unlock(&lock);
        errno = ESRCH;
        return -1;
    }
    ios_env_t *copy = retain(source->local);
    release(target->local);
    target->local = copy;
    pthread_mutex_unlock(&lock);
    return 0;
}

void ios_env_get_stats(int *total_threads, int *total_vars) {
    int count = 0, vars = 0;
    pthread_mutex_lock(&lock);
    for (env_thread_t *t = threads; t; t = t->next) {
        if (t->local) {
            count++;
            vars += (int)t->local->count;
        }
    }
    pthread_mutex_unlock(&lock);
    if (total_threads) *total_threads = count;
    if (total_vars) *total_vars = vars;
}

#include "ios_trace.h"
//
//  ios_system.m
//
//  Created by Nicolas Holzschuch on 17/11/2017.
//  Copyright © 2017 N. Holzschuch. All rights reserved.
//

#import <UIKit/UIKit.h>

#include "ios_system.h"
#include "ios_session_manager.h"
#include "ios_env_manager.h"
#include "ios_interpreter_pool.h"
#include "ios_buffered_pipe.h"
#include "ios_pipeline.h"
#include "ios_shell_parser.h"
#include "ios_shell_words.h"
#include "ios_command_lookup.h"

// ios_system(cmd): Executes the command in "cmd". The goal is to be a drop-in replacement for system(), as much as possible.
// We assume cmd is the command. If vim has prepared '/bin/sh -c "(command -arguments) < inputfile > outputfile",
// it is easier to remove the "/bin/sh -c" part before calling ios_system than inside ios_system.
// See example in (iVim) os_unix.c
//
// ios_executable(cmd): returns true if the command is one of the commands defined in ios_system, and can be executed.
// This is because mch_can_exe (called by executable()) checks for the existence of binaries with the same name in the
// path. Our commands don't exist in the path.
//
// ios_popen(cmd, type): returns a FILE*, executes cmd, and thread_output into input of cmd (if type=="w") or
// the reverse (if type == "r").

#include <pthread.h>
#include <locale.h>
#include <xlocale.h>
#include <sys/stat.h>
#include <libgen.h> // for basename()
#include <dlfcn.h>  // for dlopen()/dlsym()/dlclose()
#include <glob.h>   // for wildcard expansion
#include "ios_getopt_state.h"
// Sideloading: when you compile yourself, as opposed to uploading on the app store
// If true, all commands are enabled + debug messages if dylib not found.
// If false, you get a smaller set, but compliance with AppStore rules.
// *Must* be false in the main branch releases.
// Commands that can be enabled only if sideLoading: chgrp, chown, df, id, w.
bool sideLoading = false; 
// Should the main thread be joined (which means it takes priority over other tasks)? 
// Default value is true, which makes sense for shell-like applications.
// Should be set to false if significant user interaction is carried by the app and 
// the app takes responsibility for waiting for the command to terminate. 
bool joinMainThread = true;
static __thread bool synchronousDispatch;

int ios_run_synchronously(const char *command) {
    bool saved = synchronousDispatch;
    synchronousDispatch = true;
    int result = ios_system(command);
    synchronousDispatch = saved;
    return result;
}
static NSString* ios_bookmarkDictionaryName = @"bookmarkNames";
// Include file for getrlimit/setrlimit:
#include <sys/resource.h>
// Include file for ioctl/TIOCGWINSZ:
#include <sys/ioctl.h>
static struct rlimit limitFilesOpen;
extern void display_alert(NSString* title, NSString* message);

extern __thread int    __db_getopt_reset;
__thread FILE* thread_stdin;
__thread FILE* thread_stdout;
__thread FILE* thread_stderr;
__thread void* thread_context;

FILE* ios_stdin(void) {
    return thread_stdin;
}

FILE* ios_stdout(void) {
    return thread_stdout;
}

FILE* ios_stderr(void) {
    return thread_stderr;
}

void* ios_context(void) {
    return thread_context;
}

// Parameters for each session. We can have multiple sessions running in parallel.
// sessionParameters definition moved to ios_session_manager.h

static void initSessionParameters(sessionParameters* sp) {
    NSFileManager *fileManager = [[NSFileManager alloc] init];
    sp->isMainThread = TRUE;
    sp->current_command_root_thread = 0;
    sp->lastThreadId = 0;
    sp->mainThreadId = 0;
    NSString* currentDirectory = [fileManager currentDirectoryPath];
    strcpy(sp->currentDir, [currentDirectory UTF8String]);
    strcpy(sp->previousDirectory, [currentDirectory UTF8String]);
    sp->localMiniRoot[0] = 0;
    sp->global_errno = 0;
    sp->stdin = stdin;
    sp->stdout = stdout;
    sp->stderr = stderr;
    sp->tty = stdin;
    sp->context = nil;
    sp->numCommandsAllocated = 10; // 10 slots available to store commands, will realloc if more needed.
    sp->commandName = malloc(sizeof(char*) * sp->numCommandsAllocated);
    for (int i = 0; i < sp->numCommandsAllocated; i++) {
        sp->commandName[i] = malloc(sizeof(char) * NAME_MAX);
    }
    sp->commandName[0][0] = 0;
    sp->numCommand = 0;
    strcpy(sp->columns, "80");
    strcpy(sp->lines, "80");
    sp->activePager = FALSE;
}

void ios_setBookmarkDictionaryName(NSString* name) {
    ios_bookmarkDictionaryName = name;
}

const char* ios_getBookmarkedVersion(const char* p) {
    // p is a directory. Get the bookmarked version to make it shorter:
    NSString* pathString = [NSString stringWithUTF8String:p];
    NSString* privatePrefix = @"/private";
    if ([pathString hasPrefix:privatePrefix]) {
        pathString = [pathString substringFromIndex:[privatePrefix length]];
    }
    NSString *homePath;
    homePath = [[NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) lastObject] stringByDeletingLastPathComponent];
    if ([homePath hasPrefix:privatePrefix]) {
        homePath = [homePath substringFromIndex:[privatePrefix length]];
    }
    // IOS_TRACE(@"ios_getBookmarkedVersion: %s %s", homePath.UTF8String, pathString.UTF8String);
    if ([pathString hasPrefix:homePath]) {
        pathString = [pathString stringByReplacingOccurrencesOfString:homePath withString:@"~"];
        return pathString.UTF8String;
    }
    if (ios_bookmarkDictionaryName == nil) {
        return p;
    }
    NSDictionary *tildeExpansionDictionary = [[NSUserDefaults standardUserDefaults] dictionaryForKey:ios_bookmarkDictionaryName];
    if (tildeExpansionDictionary == nil) {
        return p;
    }
    NSString* foundString = @"";
    for (NSString* bookmark in tildeExpansionDictionary) {
        NSString* bookmarkPath = tildeExpansionDictionary[bookmark];
        if ([bookmarkPath hasPrefix:privatePrefix]) {
            bookmarkPath = [bookmarkPath substringFromIndex:[privatePrefix length]];
        }
        if ([pathString hasPrefix:bookmarkPath]) {
            NSString* testString = [pathString stringByReplacingOccurrencesOfString:bookmarkPath withString:[@"~" stringByAppendingString: bookmark]];
            if ((foundString.length == 0) || (testString.length < foundString.length))
                foundString = testString;
        }
    }
    if (foundString.length > 0)
        return foundString.UTF8String;
    return p;
}

// Thread-local session reference and parameters pointer
// Each thread holds a reference to prevent session deletion while in use
static __thread ios_session_ref_t* currentSessionRef = NULL;
static __thread sessionParameters* currentSession = NULL;

ios_env_t **ios_env_session_slot(void) {
    return currentSession ? &currentSession->environment : NULL;
}

static NSMutableDictionary *sessionAliases(void) {
    return currentSession ? (__bridge NSMutableDictionary *)currentSession->aliases : nil;
}

static NSArray<NSString *> *lookupAlias(NSString *name) {
    NSDictionary *aliases = sessionAliases();
    @synchronized (aliases) {
        return name ? aliases[name] : nil;
    }
}

// Python3 multiple interpreters:
// limit to 6 = 1 kernel, 4 notebooks, one extra.
static const int MaxPythonInterpreters = 6; // const so we can allocate an array
int numPythonInterpreters = MaxPythonInterpreters; // Apps can overwrite this
static bool PythonIsRunning[MaxPythonInterpreters];
static int currentPythonInterpreter = 0;
static bool showPythonInterpreterAlert = true;
// Same with perl:
static const int MaxPerlInterpreters = 4; // const so we can allocate an array
// cpan starts perl Makefile.PL, which starts perl -e print Version, so at least 3.
int numPerlInterpreters = MaxPerlInterpreters; // Apps can overwrite this
static bool PerlIsRunning[MaxPerlInterpreters];
static int currentPerlInterpreter = 0;
// same with TeX, with a twist:
static const int MaxTeXInterpreters = 2; // const so we can allocate an array
// (La)TeX can start another (La)TeX command for TikZ
int numTeXInterpreters = MaxTeXInterpreters; // Apps can overwrite this
static bool TeXIsRunning[MaxTeXInterpreters];
static int currentTeXInterpreter = 0;
NSArray *TeXcommands = nil; // initialized later
// dash: thread-local state in dash_ios, no instance limits needed
// multiple ssh (limit to 2):
static const int MaxSshCommands = 2; // const so we can allocate an array
int numSshCommands = MaxSshCommands; // Apps can overwrite this
static bool sshIsRunning[MaxSshCommands];
static int currentSshCommand = 0;
// prevent the user from running multiple curl commands too:
static bool curlIsRunning = false;

// Command resolution cache: commandName → resolved info
// Caches dlopen handles, function pointers, and PATH search results
// Invalidated only on app restart (in-memory only)
static NSMutableDictionary<NSString*, NSDictionary*>* commandResolutionCache = nil;

// Direct function pointer registry: commandName → function pointer.
// Bypasses dlsym entirely — immune to symbol stripping in release/archive builds.
// Only populated by explicit registerCommandFunction() calls from the host app.
static NSMutableDictionary<NSString*, NSValue*>* registeredCommandFunctions = nil;

// pointers for sh sessions:
char* sh_session = "sh_session";
char* inExtension_session = "inExtension";

// replace system-provided exit() by our own:
void ios_exit(int n) {
    if (currentSession != NULL) {
        currentSession->global_errno = n;
    }

    // Use pthread_exit - each command runs in its own fresh thread
    // Thread-local state is automatically cleaned up when thread exits
    pthread_exit((void *)(intptr_t)n);
}

void set_session_errno(int n) {
    if (currentSession != NULL) {
        currentSession->global_errno = n;
    }
}

// Replace standard abort and exit functions with ours:
// We also do this using #define, but this is for the unmodified code.
void abort(void) {
    ios_exit(1);
}
void exit(int n) {
    ios_exit(n);
}
void _exit(int n) {
    ios_exit(n);
}
//

static __thread bool is_command_thread;
static __thread locale_t command_locale;
static __thread char command_locale_name[256];

static const char *commandLocaleName(int category, const char *name) {
    if (!name || *name) return name;
    const char *value = ios_getenv("LC_ALL");
    if (value && *value) return value;
    const char *variable = NULL;
    switch (category) {
    case LC_COLLATE: variable = "LC_COLLATE"; break;
    case LC_CTYPE: variable = "LC_CTYPE"; break;
    case LC_MONETARY: variable = "LC_MONETARY"; break;
    case LC_NUMERIC: variable = "LC_NUMERIC"; break;
    case LC_TIME: variable = "LC_TIME"; break;
    case LC_MESSAGES: variable = "LC_MESSAGES"; break;
    }
    if (variable) {
        value = ios_getenv(variable);
        if (value && *value) return value;
    }
    value = ios_getenv("LANG");
    return value && *value ? value : "C";
}

char *ios_command_setlocale(int category, const char *name) {
    int mask;
    switch (category) {
    case LC_ALL: mask = LC_ALL_MASK; break;
    case LC_COLLATE: mask = LC_COLLATE_MASK; break;
    case LC_CTYPE: mask = LC_CTYPE_MASK; break;
    case LC_MONETARY: mask = LC_MONETARY_MASK; break;
    case LC_NUMERIC: mask = LC_NUMERIC_MASK; break;
    case LC_TIME: mask = LC_TIME_MASK; break;
    case LC_MESSAGES: mask = LC_MESSAGES_MASK; break;
    default: mask = 0;
    }
    if (!mask) {
        errno = EINVAL;
        return NULL;
    }
    if (name) {
        locale_t base = duplocale(command_locale ?: LC_GLOBAL_LOCALE);
        if (!base) return NULL;
        locale_t next = newlocale(mask, commandLocaleName(category, name), base);
        if (!next) {
            if (base) freelocale(base);
            return NULL;
        }
        if (base && base != next) freelocale(base);
        if (!uselocale(next)) {
            freelocale(next);
            return NULL;
        }
        if (command_locale) freelocale(command_locale);
        command_locale = next;
    }
    locale_t active = command_locale ? command_locale : uselocale(NULL);
    const char *result = querylocale(mask, active);
    if (!result) return NULL;
    strlcpy(command_locale_name, result, sizeof(command_locale_name));
    return command_locale_name;
}

static void cleanupCommandLocale(void) {
    if (!command_locale) return;
    uselocale(LC_GLOBAL_LOCALE);
    freelocale(command_locale);
    command_locale = NULL;
}


int canSetSignal(void) {
    return !is_command_thread && (!currentSession || currentSession->context != inExtension_session);
}

#undef signal
sig_t ios_signal(int value, sig_t function) {
    if (canSetSignal()) return signal(value, function);
    errno = ENOTSUP;
    return SIG_ERR;
}

int ios_sigaction(int value, const struct sigaction *action, struct sigaction *previous) {
    if (!action || canSetSignal()) return sigaction(value, action, previous);
    errno = ENOTSUP;
    return -1;
}

NSString *ios_getLogicalPWD(const void* sessionId) {
    ios_session_manager_init();

    // Get session (thread-safe)
    ios_session_ref_t* ref = ios_session_get(sessionId);
    if (ref == NULL) {
        return nil;
    }

    sessionParameters* session = ios_session_get_params(ref);
    ios_session_read_lock(session);
    NSString* result = @(session->currentDir);
    ios_session_read_unlock(session);

    // Release reference
    ios_session_release(ref);

    return result;
}

#undef getenv
void ios_setWindowSize(int width, int height, const void* sessionId) {
    // You can set the window size for a session that is not currently running (e.g. because "sh_session" is running).
    // So we set it without calling ios_switchSession:
    ios_session_manager_init();

    ios_session_ref_t* ref = ios_session_get(sessionId);
    if (ref == NULL) {
        return;
    }

    sessionParameters* resizedSession = ios_session_get_params(ref);

    // Acquire write lock since we're modifying session data
    ios_session_write_lock(resizedSession);
    snprintf(resizedSession->columns, sizeof(resizedSession->columns), "%d", MAX(0, MIN(width, 9999)));
    snprintf(resizedSession->lines, sizeof(resizedSession->lines), "%d", MAX(0, MIN(height, 9999)));
    ios_env_set_session_value(&resizedSession->environment, "COLUMNS", resizedSession->columns);
    ios_env_set_session_value(&resizedSession->environment, "LINES", resizedSession->lines);
    ios_env_set_session_value(&resizedSession->environment, "ROWS", resizedSession->lines);
    // Also send SIGWINCH to the main thread of resizedSession:
    if (resizedSession->current_command_root_thread != NULL) {
        pthread_kill(resizedSession->current_command_root_thread, SIGWINCH);
    }
    if (resizedSession->lastThreadId != NULL) {
        pthread_kill(resizedSession->lastThreadId, SIGWINCH);
    }
    if (resizedSession->mainThreadId != NULL) {
        pthread_kill(resizedSession->mainThreadId, SIGWINCH);
    }

    // Release write lock and session reference
    ios_session_write_unlock(resizedSession);
    ios_session_release(ref);
}

extern char* libc_getenv(const char* variableName);
static __thread char randomValue[6];
char * ios_getenv(const char *name) {
    if (!name) return NULL;
    if (strcmp(name, "RANDOM") == 0) {
        sprintf(randomValue, "%d", random()&0x7FFF);
        return randomValue;
    }
    return libc_getenv(name);
}

void ios_IsMainThread(bool value) {
    currentSession->isMainThread = value;
}

int ios_getCommandStatus(void) {
    if (currentSession != NULL) return currentSession->global_errno;
    else return 0;
}

extern const char* ios_progname(void) {
    if (!currentSession) return getprogname();
    static __thread char name[NAME_MAX];
    ios_session_read_lock(currentSession);
    int index = currentSession->numCommand > 0 ? currentSession->numCommand - 1 : 0;
    strlcpy(name, currentSession->commandName[index], sizeof(name));
    ios_session_read_unlock(currentSession);
    return name;
}

const char* ios_expandtilde(const char *login) {
    // expand "~something" with the content of userPreference dictionary (to be set by each app)
    // About the same behaviour as:
    // struct passwd *pw = getpwnam(name);
    // return pw ? pw->pw_dir : 0;
    NSDictionary *tildeExpansionDictionary = [[NSUserDefaults standardUserDefaults] dictionaryForKey:ios_bookmarkDictionaryName];
    if (tildeExpansionDictionary != nil) {
        NSString* name = [NSString stringWithUTF8String:login];
        NSString* expandedPath = tildeExpansionDictionary[name];
        if (expandedPath != nil) {
            return [expandedPath UTF8String];
        }
    }
    return NULL;
}

typedef struct _functionParameters {
    int argc;
    char** argv;
    char** argv_ref;
    int (*function)(int ac, char** av);
    FILE *stdin, *stdout, *stderr;
    void* context;
    void* dlHandle;
    bool isPipeIn;
    bool isPipeOut;
    bool isPipeErr;
    bool backgroundCommand;
    int  numInterpreter;                          // Legacy: slot number for backward compat
    ios_interp_slot_handle_t* interp_handle;     // New: thread-safe interpreter slot handle
    pthread_t thread_id;                          // Thread running this command
    bool storeRootThread;
    ios_env_t *environment;
    bool allowExport;
    bool waitForWorker;
    sessionParameters* session;
    ios_cancel_scope_t *cancel;
    pid_t pid;                                    // Thread-local pid for this command
} functionParameters;

extern pthread_mutex_t pid_mtx;
// Native tools resolve relative paths against one process-wide cwd. Hold
// ownership from before parsing (globs, redirects) through worker cleanup.
// Stages in the same session must be able to run together to drain pipes.
// Never wait for another session while holding ios_system_mutex or pid_mtx.
static pthread_mutex_t cwdMutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t cwdAvailable = PTHREAD_COND_INITIALIZER;
static sessionParameters *cwdOwner;
static unsigned cwdUsers;
static int savedCwd = -1;
static NSString *savedCwdPath;

extern bool ios_async_should_stop(void);
extern int ios_async_begin_dispatch(sessionParameters *session);

static int acquireCwd(void) {
    pthread_mutex_lock(&cwdMutex);
    while (cwdOwner && cwdOwner != currentSession) {
        if (is_command_thread || ios_async_should_stop()) {
            pthread_mutex_unlock(&cwdMutex);
            return is_command_thread ? EBUSY : ECANCELED;
        }
        // An async kill can arrive before this command has a worker.
        const struct timespec interval = {0, 50000000};
        pthread_cond_timedwait_relative_np(&cwdAvailable, &cwdMutex, &interval);
    }
    if (ios_async_should_stop()) {
        pthread_mutex_unlock(&cwdMutex);
        return ECANCELED;
    }
    if (!cwdOwner) {
        ios_session_read_lock(currentSession);
        NSString *directory = @(currentSession->currentDir);
        ios_session_read_unlock(currentSession);
        savedCwd = open(".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        // A sandbox may allow getcwd but deny opening the launch directory.
        if (savedCwd < 0) savedCwdPath = NSFileManager.defaultManager.currentDirectoryPath;
        if ((savedCwd < 0 && !savedCwdPath) ||
            ![NSFileManager.defaultManager changeCurrentDirectoryPath:directory]) {
            int error = errno ?: EACCES;
            if (savedCwd >= 0) close(savedCwd);
            savedCwd = -1;
            pthread_mutex_unlock(&cwdMutex);
            return error;
        }
        cwdOwner = currentSession;
    }
    cwdUsers++;
    pthread_mutex_unlock(&cwdMutex);
    return 0;
}

// Reserve the worker's reference before pthread_create. A detached worker
// can outlive the dispatching thread, including when joinMainThread is false.
static void retainWorkerCwd(void) {
    pthread_mutex_lock(&cwdMutex);
    cwdUsers++;
    pthread_mutex_unlock(&cwdMutex);
}

static void releaseCwd(void *unused) {
    pthread_mutex_lock(&cwdMutex);
    if (--cwdUsers == 0) {
        if (savedCwd >= 0) {
            if (fchdir(savedCwd) != 0) IOS_TRACE(@"Failed restoring host cwd: %s", strerror(errno));
            close(savedCwd);
            savedCwd = -1;
        } else {
            [NSFileManager.defaultManager changeCurrentDirectoryPath:savedCwdPath];
            savedCwdPath = nil;
        }
        cwdOwner = NULL;
        pthread_cond_broadcast(&cwdAvailable);
    }
    pthread_mutex_unlock(&cwdMutex);
}

extern _Atomic(int) cleanup_counter;
extern void ios_releaseBackgroundThread(pthread_t thread);
extern void ios_setCurrentPid(pid_t pid);
extern void startedPreparingWebAssemblyCommand(void);

static void cleanup_function(void* parameters) {
    // This function is called when pthread_exit() or ios_kill() is called
    pthread_t current_thread = pthread_self();
    functionParameters *p = (functionParameters *) parameters;
    IOS_TRACE(@"[cleanup_function] ENTRY: parameters=%p", parameters);
    bool backgroundCommand = p->backgroundCommand;
    char* commandName = p->argv[0];
    char currentSessionCommandName[NAME_MAX] = "";
    char parentName[NAME_MAX] = "";
    bool toNonInteractive = false;
    ios_session_write_lock(currentSession);
    if (currentSession->numCommand > 0) {
        int index = --currentSession->numCommand;
        strlcpy(currentSessionCommandName, currentSession->commandName[index], NAME_MAX);
        if (index > 0) strlcpy(parentName, currentSession->commandName[index - 1], NAME_MAX);
    }
    ios_session_write_unlock(currentSession);
    IOS_TRACE(@"cleanup_function: %s thread_id %x pid: %d stdin %d stdout %d stderr %d isPipeOut %d", commandName, current_thread, ios_currentPid(), fileno(p->stdin), fileno(p->stdout), fileno(p->stderr), p->isPipeOut);
    IOS_TRACE(@"currentSession->commandName: %s root_thread: %x", currentSessionCommandName, currentSession->current_command_root_thread);
    IOS_TRACE(@"Num commands stored: %d", currentSession->numCommand);
    if ((strcmp(commandName, "less") == 0) || (strcmp(commandName, "more") == 0)) {
        if ((strlen(currentSessionCommandName) > 0)
            && (strcmp(currentSessionCommandName, "less") != 0)
            && (strcmp(currentSessionCommandName, "more") != 0)) {
            // Command was "root_command | sthg | less". We need to kill root command.
            // If less itself started another command, then currentSession->commandName is "".
            // Unless less / more was started as a pager, in which case don't kill root command (e.g. for man and ipython help).
            ios_session_request_cancel(currentSession);
            while (fgetc(thread_stdin) != EOF) { } // flush input, otherwise previous command gets blocked.
        } else {
            // but for python or ipython help(), flush the content of stdin:
            if (parentName[0] &&
                ((strncmp(parentName, "ipython", 7) == 0) ||
                 (strncmp(parentName, "isympy", 6) == 0) ||
                 (strncmp(parentName, "python", 6) == 0))) {
                while (fgetc(thread_stdin) != EOF) { } // flush input to help() command
                if (strncmp(parentName, "python", 6) == 0) {
                    toNonInteractive = true;
                }
            }
        }
        currentSession->activePager = FALSE;
    }
    // If the command was started as a pipe, we wait for the first command to finish sending data
    // There is an exception for ssh, which can be started by scp or sftp. They will wait for it.
    // Dash handles its own pipes; ssh is waited on by scp/sftp
    if ((!p->waitForWorker) && p->isPipeOut
        && (strcmp(commandName, "ssh") != 0)
        && (strcmp(commandName, "dash") != 0)) {
        if (currentSession->current_command_root_thread != 0) {
            if (currentSession->current_command_root_thread != current_thread) {
                IOS_TRACE(@"Thread %x is waiting for root_thread of currentSession: %x \n", current_thread, currentSession->current_command_root_thread);
                while ((currentSession->current_command_root_thread != 0) && (currentSession->current_command_root_thread != current_thread)) {
                    fflush(thread_stdout);
                    fflush(thread_stderr);
                }
                IOS_TRACE(@"Thread %x is done waiting for root_thread of currentSession: %x \n", current_thread, currentSession->current_command_root_thread);
            } else {
                IOS_TRACE(@"Terminating root_thread of currentSession %x \n", current_thread);
                currentSession->current_command_root_thread = 0;
            }
        }
    }
    fflush(thread_stdin);
    fflush(thread_stdout);
    fflush(thread_stderr);
    // release parameters:
    IOS_TRACE(@"Terminating command: %s thread_id %x stdin %d stdout %d stderr %d isPipeOut %d", commandName, current_thread, fileno(p->stdin), fileno(p->stdout), fileno(p->stderr), p->isPipeOut);
    // Specific to run multiple python3 interpreters:
    NSString* commandNameString = [NSString stringWithCString: commandName encoding:NSUTF8StringEncoding];
    // Can we close stdin too?
    bool mustCloseStdin = p->isPipeIn;

    // Release interpreter slot if one was acquired
    if (p->interp_handle != NULL) {
        ios_interpreter_type_t type = ios_interp_get_type(p->interp_handle);
        IOS_TRACE(@"Releasing %s interpreter slot %d", ios_interp_type_name(type), p->numInterpreter);
        ios_interp_release(p->interp_handle);
        p->interp_handle = NULL;

        // Python interpreters should not close stdin
        if (type == IOS_INTERP_PYTHON) {
            mustCloseStdin = false;
        }
    }
    // Legacy fallback for old-style interpreter tracking (remove after full migration)
    else if (strncmp(commandName, "python", 6) == 0) {
        PythonIsRunning[p->numInterpreter] = false;
        mustCloseStdin = false;
    }
    else if (strncmp(commandName, "perl", 4) == 0) {
        PerlIsRunning[p->numInterpreter] = false;
    } else if ([TeXcommands containsObject: commandNameString]) {
        TeXIsRunning[p->numInterpreter] = false;
    } else if ((strcmp(commandName, "ssh") == 0) || (strcmp(commandName, "scp") == 0) || (strcmp(commandName, "sftp") == 0)) {
        IOS_TRACE(@"Ending a ssh command: %d", p->numInterpreter);
        sshIsRunning[p->numInterpreter] = false;
    } else if (strcmp(commandName, "curl") == 0) {
        IOS_TRACE(@"Ending a curl command.");
        curlIsRunning = false;
    }
    bool isWasm = strcmp(p->argv[0], "wasm") == 0;
    for (int i = 0; i < p->argc; i++) free(p->argv_ref[i]);
    free(p->argv_ref);
    free(p->argv);
    bool isLastThread = (currentSession->lastThreadId == current_thread);
    bool mustCloseStderr = p->isPipeErr && p->stderr != p->stdin && p->stderr != p->stdout;
    // Some programs stop waiting as soon as stdout/stderr close (which makes sense)
    // This fclose does close the fileno, but I find it re-opened later.
    cleanup_counter++;
    // Drain any PID allocation already in progress.
    while (pthread_mutex_trylock(&pid_mtx) != 0) { }
    pthread_mutex_unlock(&pid_mtx);
    if (mustCloseStderr) {
        IOS_TRACE(@"Closing stderr (mustCloseStderr): %d \n", fileno(p->stderr));
        int res = fclose(p->stderr);
    }
    bool mustCloseStdout = p->isPipeOut && p->stdout != p->stdin;
    if (mustCloseStdout) {
        int fd = fileno(p->stdout);
        IOS_TRACE(@"Closing stdout (mustCloseStdout): %d \n", fileno(p->stdout));
        int res = fclose(p->stdout);
        // Add close(fd) as well? 
        IOS_TRACE(@"Result of closing stdout (mustCloseStdout): %d flag: %d\n", res, fcntl(fd, F_GETFD, 0));
    }
    if (mustCloseStdin) {
        if (isWasm) {
            // Don't close stdin for Wasm commands piped into others, but do it for files
            char filePath[MAXPATHLEN];
            if (fcntl(fileno(p->stdin), F_GETPATH, filePath) < 0)
                mustCloseStdin &= false;
        }
        // commands started by Python: Python will close stdin (Lua and Perl? not broken, AFAIK)
        if (strncmp(parentName, "python", 6) == 0) {
            // IOS_TRACE(@"Command started by Python, not closing stdin: %d \n", fileno(p->stdin));
            mustCloseStdin &= false;
        }
    }
    if (mustCloseStdin) {
        IOS_TRACE(@"Closing stdin (mustCloseStdin): %d \n", fileno(p->stdin));
        int res = fclose(p->stdin);
    }
    if (p->dlHandle && (p->dlHandle != RTLD_SELF) && (p->dlHandle != RTLD_MAIN_ONLY)
        && (p->dlHandle != RTLD_DEFAULT) && (p->dlHandle != RTLD_NEXT))
        dlclose(p->dlHandle);

    free(parameters); // This was malloc'ed in ios_system
    if (isLastThread) {
        IOS_TRACE(@"Terminating lastthread of currentSession %x lastThreadId %x pid: %d\n", current_thread, currentSession->lastThreadId, ios_currentPid());
        currentSession->lastThreadId = 0;
    } else {
        IOS_TRACE(@"Current thread %x lastthread %x pid: %d\n", pthread_self(), currentSession->lastThreadId, ios_currentPid());
    }
    if (backgroundCommand) {
        // If it's a background command, call ios_releaseBackgroundThread:
        // IOS_TRACE(@"Releasing a backgroundCommand\n");
        ios_releaseBackgroundThread(current_thread);
    } else {
        if (toNonInteractive) {
            ios_stopInteractive();
        }
        ios_releaseThread(current_thread);
    }
    if (currentSession->current_command_root_thread == current_thread) {
        currentSession->current_command_root_thread = 0;
    }
    if (currentSession->mainThreadId == current_thread) {
        currentSession->mainThreadId = 0;
    }

    // Cleanup per-thread environment and locale.
    ios_env_cleanup_thread();
    ios_cancel_release(ios_current_cancel);
    ios_current_cancel = NULL;
    cleanupCommandLocale();

    cleanup_counter--;
    IOS_TRACE(@"returning from cleanup_function, session: %p\n", currentSession->context);
    releaseCwd(NULL);
}

static void* run_function(void* parameters) {
    functionParameters *p = (functionParameters *) parameters;

    // Set thread-local pid from parameters (passed from calling thread)
    ios_setCurrentPid(p->pid);

    IOS_TRACE(@"Storing thread_id: %x pid: %d isPipeOut: %x isPipeErr: %x stdin %d stdout %d stderr %d command= %s\n", pthread_self(), ios_currentPid(), p->isPipeOut, p->isPipeErr,
          (p->stdin == nil) ? -1 : fileno(p->stdin),
          (p->stdout == nil) ? -1 : fileno(p->stdout),
          (p->stderr == nil) ? -1 : fileno(p->stderr), p->argv[0]);
    ios_storeThreadId(pthread_self());

    if (p->storeRootThread && (p->session != NULL)) {
        IOS_TRACE(@"Storing thread_id: %x as root_thread\n", pthread_self());
        p->session->current_command_root_thread = pthread_self();
    }
    // IOS_TRACE(@"Starting command: %s thread_id %x", p->argv[0], pthread_self());
    // re-initialize for getopt:
    optind = 1;
    opterr = 1;
    optreset = 1;
    __db_getopt_reset = 1;
    thread_stdin  = p->stdin;
    thread_stdout = p->stdout;
    thread_stderr = p->stderr;
    thread_context = p->context;
    currentSession = p->session;
    ios_current_cancel = p->cancel;
    if ((strcmp(p->argv[0], "less") == 0) || (strcmp(p->argv[0], "more") == 0)) {
        if (currentSession != nil) currentSession->activePager = TRUE;
    }

    is_command_thread = true;
    // Signal dispositions are process-wide. Block SIGPIPE only on this
    // disposable worker so a closed pipe returns EPIPE to the writer.
    sigset_t blocked;
    sigemptyset(&blocked);
    sigaddset(&blocked, SIGPIPE);
    pthread_sigmask(SIG_BLOCK, &blocked, NULL);

    // Because some commands change argv, keep a local copy for release.
    p->argv_ref = (char **)malloc(sizeof(char*) * (p->argc + 1));
    for (int i = 0; i < p->argc; i++) p->argv_ref[i] = p->argv[i];
    IOS_TRACE(@"[run_function] About to push cleanup, p=%p parameters=%p", p, parameters);
    int retval = 1;
    pthread_cleanup_push(cleanup_function, parameters);

    // Run the command - each command gets a fresh thread, so no longjmp needed
    // If the command calls exit(), pthread_exit() is used and cleanup runs
    @try
    {
        if (ios_env_use(p->environment) < 0) ios_exit(1);
        ios_env_allow_export(p->allowExport);
        retval = p->function(p->argc, p->argv);
        if (currentSession != nil) currentSession->global_errno = retval;
    }
    @catch (NSException *exception)
    {
      if (currentSession) currentSession->global_errno = 1;
      // Print exception information.
      IOS_TRACE( @"NSException caught" );
      IOS_TRACE( @"Name: %@", exception.name);
      IOS_TRACE( @"Reason: %@", exception.reason );
        fprintf(thread_stderr, "Command %s was interrupted because it triggered a system exception: %s: %s\n", p->argv[0], exception.name.UTF8String, exception.reason.UTF8String);
    }

    pthread_cleanup_pop(1);  // Always call cleanup
    return (void *)(intptr_t)retval;
}

static NSString* miniRoot = nil; // limit operations to below a certain directory (~, usually).
static NSArray<NSString*> *allowedPaths = nil;
static NSDictionary *commandList = nil;
NSArray *backgroundCommandList = nil;
// Mutex to protect global state during parallel pipeline execution
static pthread_mutex_t ios_system_mutex = PTHREAD_MUTEX_INITIALIZER;

void initializeEnvironment(void) {
    // setup a few useful environment variables
    // Initialize paths for application files, including history.txt and keys
    NSString *docsPath;
    if (miniRoot == nil) docsPath = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) lastObject];
    else docsPath = miniRoot;
    
    // Where the executables are stored: $PATH + ~/Library/bin + ~/Documents/bin
    // Add content of old PATH to this. PATH *is* defined in iOS, surprising as it may be.
    // I'm not going to erase it, so we just add ourselves.
    // Sometimes, we go through main several times, so make sure we only append to PATH once
    NSString *fullCommandPath = [NSString stringWithUTF8String:ios_getenv("PATH") ?: ""] ?: @"";
    if (![fullCommandPath containsString:@"Documents/bin"]) {
        NSString *binPath = [docsPath stringByAppendingPathComponent:@"bin"];
        fullCommandPath = [[binPath stringByAppendingString:@":"] stringByAppendingString:fullCommandPath];
        ios_setenv("PATH", fullCommandPath.UTF8String, 1); // 1 = override existing value
    }
    ios_setenv("APPDIR", [[NSBundle mainBundle] resourcePath].UTF8String, 1);
    ios_setenv("PATH_LOCALE", docsPath.UTF8String, 0); // CURL config in ~/Documents/ or [Cloud Drive]/

    ios_setenv("TERM", "xterm", 1); // 1 = override existing value
    ios_setenv("TMPDIR", NSTemporaryDirectory().UTF8String, 0); // tmp directory
    ios_setenv("CLICOLOR", "1", 1);
    ios_setenv("LSCOLORS", "ExFxBxDxCxegedabagacad", 0); // colors for ls on black background
    
    // We can't write in $HOME so we need to set the position of config files:
    ios_setenv("SSH_HOME", docsPath.UTF8String, 0);  // SSH keys in ~/Documents/.ssh/ or [Cloud Drive]/.ssh
    ios_setenv("DIG_HOME", docsPath.UTF8String, 0);  // .digrc is in ~/Documents/.digrc or [Cloud Drive]/.digrc
    ios_setenv("CURL_HOME", docsPath.UTF8String, 0); // CURL config in ~/Documents/ or [Cloud Drive]/
    ios_setenv("CURLOPT_SSH_KNOWNHOSTS", [docsPath stringByAppendingPathComponent:@".ssh/known_hosts"].UTF8String, 0);
    ios_setenv("SSL_CERT_FILE", [docsPath stringByAppendingPathComponent:@"cacert.pem"].UTF8String, 0); // SLL cacert.pem in ~/Documents/cacert.pem or [Cloud Drive]/cacert.pem
    // iOS already defines "HOME" as the home dir of the application
    for (int i = 0; i < MaxPythonInterpreters; i++) PythonIsRunning[i] = false;
    for (int i = 0; i < MaxPerlInterpreters; i++) PerlIsRunning[i] = false;
    NSString *libPath = [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES) lastObject];
    // environment variables for Python:
    ios_setenv("PYTHONHOME", libPath.UTF8String, 0);  // Python files are in ~/Library/lib/python[23].x/
    // XDG setup directories (~/Library/Caches, ~/Library/Preferences):
    ios_setenv("XDG_CACHE_HOME", [libPath stringByAppendingPathComponent:@"Caches"].UTF8String, 0);
    ios_setenv("XDG_CONFIG_HOME", [libPath stringByAppendingPathComponent:@"Preferences"].UTF8String, 0);
    ios_setenv("XDG_STATE_HOME", libPath.UTF8String, 0);
    ios_setenv("XDG_DATA_HOME", libPath.UTF8String, 0);
    // if we use Python, we define a few more environment variables:
    ios_setenv("PYTHONEXECUTABLE", "python3", 0);  // Python executable name for python3
    ios_setenv("PYZMQ_BACKEND", "cffi", 0);
    // Configuration files are in $HOME (and hidden)
    ios_setenv("JUPYTER_CONFIG_DIR", [docsPath stringByAppendingPathComponent:@".jupyter"].UTF8String, 0);
    ios_setenv("IPYTHONDIR", [docsPath stringByAppendingPathComponent:@".ipython"].UTF8String, 0);
    ios_setenv("MPLCONFIGDIR", [docsPath stringByAppendingPathComponent:@".config/matplotlib"].UTF8String, 0);
    // hg config file in ~/Documents/.hgrc
    ios_setenv("HGRCPATH", [docsPath stringByAppendingPathComponent:@".hgrc"].UTF8String, 0);
    if (![fullCommandPath containsString:@"Library/bin"]) {
        NSString *binPath = [libPath stringByAppendingPathComponent:@"bin"];
        fullCommandPath = [[binPath stringByAppendingString:@":"] stringByAppendingString:fullCommandPath];
    }
    if (!sideLoading) {
        // If we're not sideloading, executeables will also be in the Application directory
        NSString *mainBundlePath = [[NSBundle mainBundle] resourcePath];
        NSString *mainBundleLibPath = [mainBundlePath stringByAppendingPathComponent:@"Library"];
        // if we're not sideloading, all "executable" files are in the AppDir:
        // $APPDIR/Library/bin3
        NSString *binPath = [mainBundleLibPath stringByAppendingPathComponent:@"bin3"];
        fullCommandPath = [[binPath stringByAppendingString:@":"] stringByAppendingString:fullCommandPath];
        // $APPDIR/Library/bin
        binPath = [mainBundleLibPath stringByAppendingPathComponent:@"bin"];
        fullCommandPath = [[binPath stringByAppendingString:@":"] stringByAppendingString:fullCommandPath];
        // $APPDIR/bin
        binPath = [mainBundlePath stringByAppendingPathComponent:@"bin"];
        fullCommandPath = [[binPath stringByAppendingString:@":"] stringByAppendingString:fullCommandPath];
    }
    ios_setenv("PATH", fullCommandPath.UTF8String, 1); // 1 = override existing value
    // Store the maximum number of file descriptors allowed:
    getrlimit(RLIMIT_NOFILE, &limitFilesOpen);
    // Initialize the array with the name of TeX commands (this might be too many commands):
    TeXcommands = @[@"amstex", @"cslatex", @"csplain", @"eplain", @"etex", @"jadetex", @"latex", @"mex", @"mllatex", @"mltex", @"pdfsclatex", @"pdfcsplain", @"pdfetex", @"pdfjadetex", @"pdflatex", @"pdfmex", @"pdftex", @"pdfxmltex", @"tex", @"texsis", @"utf8mex", @"xmltex", @"texlua", @"texluac", @"dvilualatex", @"dviluatex", @"lualatex", @"luatex", @"luahbtex", @"mptopdf", @"optex",
                    @"xetex", @"xelatex", @"dvipdfmx", @"xdvipdfmx",
        @"amstexA", @"cslatexA", @"csplainA", @"eplainA", @"etexA", @"jadetexA", @"latexA", @"mexA", @"mllatexA", @"mltexA", @"pdfsclatexA", @"pdfcsplainA", @"pdfetexA", @"pdfjadetexA", @"pdflatexA", @"pdfmexA", @"pdftexA", @"pdfxmltexA", @"texA", @"texsisA", @"utf8mexA", @"xmltexA", @"texluaA", @"texluacA", @"dvilualatexA", @"dviluatexA", @"lualatexA", @"luatexA", @"luahbtexA", @"mptopdfA", @"optexA",
                    @"xetexA", @"xelatexA",  @"dvipdfmxA", @"xdvipdfmxA"];
}

NSString * pathJoin(NSString * segmentA, NSString * segmentB);


static char* parseArgument(char* argument, char* command) {
    // expand all environment variables, convert "~" to $HOME (only if localFile)
    // we also pass the shell command for some specific behaviour (don't do this for that command)
    NSString* argumentString = [NSString stringWithCString:argument encoding:NSUTF8StringEncoding];
    // IOS_TRACE(@"parsing argument, argumentString= %s", argumentString.UTF8String);
    // If command == "export", first extract the value string here.
    NSString* variableName;
    if (strcmp(command, "export") == 0) {
        char* equalSign=strchr(argument,'=');
        if (equalSign && (strlen(equalSign) > 0)) {
            char* argumentCString=equalSign+1;
            argumentCString = unquoteArgument(argumentCString);
            variableName = [argumentString substringToIndex:(equalSign - argument)];
            argumentString = [NSString stringWithCString:argumentCString encoding:NSUTF8StringEncoding];
            // IOS_TRACE(@"parsing argument, variable name= %s argument= %s", variableName.UTF8String, argumentString.UTF8String);
        } else {
            // No equal sign, or nothing after. export_main will take care of this.
            return argument;
        }
    }
    // 1) expand environment variables, + "~" (not wildcards ? and *)
    bool cannotExpand = false;
    while ([argumentString containsString:@"$"] && !cannotExpand) {
        // It has environment variables inside. Work on them one by one.
        // position of first "$" sign:
        NSRange r1 = [argumentString rangeOfString:@"$"];
        // position of first "/" after this $ sign:
        NSRange r2 = [argumentString rangeOfString:@"/" options:NULL range:NSMakeRange(r1.location + r1.length, [argumentString length] - r1.location - r1.length)];
        // position of first ":" after this $ sign:
        NSRange r3 = [argumentString rangeOfString:@":" options:NULL range:NSMakeRange(r1.location + r1.length, [argumentString length] - r1.location - r1.length)];
        if ((r2.location == NSNotFound) && (r3.location == NSNotFound)) r2.location = [argumentString length];
        else if ((r2.location == NSNotFound) || (r3.location < r2.location)) r2.location = r3.location;
        
        NSRange  rSub = NSMakeRange(r1.location + r1.length, r2.location - r1.location - r1.length);
        NSString *variable_string = [argumentString substringWithRange:rSub];
        const char* variable = ios_getenv([variable_string UTF8String]);
        if (variable) {
            // Okay, so this one exists.
            variable_string = [[NSString stringWithCString:"$" encoding:NSUTF8StringEncoding] stringByAppendingString:variable_string];
            NSString* replacement_string = [NSString stringWithCString:variable encoding:NSUTF8StringEncoding];
            argumentString = [argumentString stringByReplacingOccurrencesOfString:variable_string withString:replacement_string];
            if ([replacement_string containsString:variable_string]) // avoid an infinite loop here
                cannotExpand = true;
        } else cannotExpand = true; // found a variable we can't expand. stop trying for this argument
    }
    // 2) Tilde conversion: replace "~" with $HOME
    // If there are multiple users on iOS, this code will need to be changed.
    // We also expand ~bookmarkName to the path for that bookmark.
    // 2a) ~ expansion. (old behaviour, kept as is for compatibility)
    if([argumentString hasPrefix:@"~"]) {
        // So it begins with "~". We can't use stringByExpandingTildeInPath because apps redefine HOME
        NSString* replacement_string;
        if (miniRoot == nil)
            replacement_string = [NSString stringWithCString:(ios_getenv("HOME") ?: "") encoding:NSUTF8StringEncoding];
        else replacement_string = miniRoot;
        if (([argumentString hasPrefix:@"~/"]) || ([argumentString hasPrefix:@"~:"]) || ([argumentString length] == 1)) {
            NSString* test_string = @"~";
            argumentString = [argumentString stringByReplacingOccurrencesOfString:test_string withString:replacement_string options:NULL range:NSMakeRange(0, 1)];
        } else {
            // 2b) expand "~something" with the content of userPreference dictionary (to be set by each app)
            NSDictionary *tildeExpansionDictionary = [[NSUserDefaults standardUserDefaults] dictionaryForKey:ios_bookmarkDictionaryName];
            if (tildeExpansionDictionary != nil) {
                NSCharacterSet* separators = [NSCharacterSet characterSetWithCharactersInString:@":/"];
                NSArray<NSString*>* components = [argumentString componentsSeparatedByCharactersInSet:separators];
                NSString* name = [components[0] substringFromIndex:1]; // remove the "~"
                NSString* expandedPath = tildeExpansionDictionary[name];
                if (expandedPath != nil) {
                    argumentString = [argumentString stringByReplacingOccurrencesOfString:components[0] withString:expandedPath options:NULL range:NSMakeRange(0, [components[0] length])];
                }
            }
        }
    }
    // Also convert ":~something" in PATH style variables
    // We don't use these yet, but we could.
    // We do this expansion only for setenv and export
    if ((strcmp(command, "setenv") == 0) || (strcmp(command, "export") == 0)) {
        // This is something we need to avoid if the command is "scp" or "sftp"
        if ([argumentString containsString:@":~"]) {
            NSString* homeDir;
            if (miniRoot == nil) homeDir = [NSString stringWithCString:(ios_getenv("HOME") ?: "") encoding:NSUTF8StringEncoding];
            else homeDir = miniRoot;
            // Only 1 possibility: ":~" (same as $HOME)
            if (homeDir.length > 0) {
                NSString* replacement_string = [@":" stringByAppendingString:homeDir];
                if ([argumentString containsString:@":~/"]) {
                    NSString* test_string = @":~/";
                    replacement_string = [replacement_string stringByAppendingString:[NSString stringWithCString:"/" encoding:NSUTF8StringEncoding]];
                    argumentString = [argumentString stringByReplacingOccurrencesOfString:test_string withString:replacement_string];
                } else if ([argumentString hasSuffix:@":~"]) {
                    NSString* test_string = @":~";
                    argumentString = [argumentString stringByReplacingOccurrencesOfString:test_string withString:replacement_string options:NULL range:NSMakeRange([argumentString length] - 2, 2)];
                } else if ([argumentString hasSuffix:@":"]) {
                    NSString* test_string = @":";
                    argumentString = [argumentString stringByReplacingOccurrencesOfString:test_string withString:replacement_string options:NULL range:NSMakeRange([argumentString length] - 2, 2)];
                }
            }
            NSDictionary *tildeExpansionDictionary = [[NSUserDefaults standardUserDefaults] dictionaryForKey:ios_bookmarkDictionaryName];
            if (tildeExpansionDictionary != nil) {
                // TODO: add :~bookmarkName/ :~bookmarkName
                NSArray<NSString*>* components = [argumentString componentsSeparatedByString:@":~"];
                NSString* result = components[0];
                for (int i = 1; i < components.count; i++) {
                    NSString* stringToAdd = components[i];
                    NSArray<NSString*>* names = [components[i] componentsSeparatedByString:@"/"];
                    NSString* test_string = names[0];
                    NSString* replacement_string = tildeExpansionDictionary[names[0]];
                    if (replacement_string != nil) {
                        // we found a name to expand
                        stringToAdd = [stringToAdd stringByReplacingOccurrencesOfString:test_string withString:replacement_string];
                        result = [[result stringByAppendingString:@":"] stringByAppendingString:stringToAdd];
                    } else {
                        result = [[result stringByAppendingString:@":~"] stringByAppendingString:stringToAdd];
                    }
                }
                argumentString = result;
            }
        }
    }
    if ([argumentString hasPrefix:@"../"] || [argumentString hasPrefix:@"./.."] || [argumentString isEqualToString:@".."]) {
        argumentString = pathJoin(@(currentSession->currentDir), argumentString);
    }
    if (strcmp(command, "export") == 0) {
        argumentString = [[variableName stringByAppendingString:@"="] stringByAppendingString:argumentString];
    }
    const char* newArgument = [argumentString UTF8String];
    // IOS_TRACE(@"After parsing: %s", newArgument);
    if (strcmp(argument, newArgument) == 0) return argument; // nothing changed
    // Make sure the argument is reallocated, so it can be free-ed
    char* returnValue = realloc(argument, strlen(newArgument) + 1);
    strcpy(returnValue, newArgument);
    return returnValue;
}

static const char* ios_expandFilename(char *filename) {
    // Quoted/escaped filenames from the caller have already been expanded.
    if (strpbrk(filename, "'\"\\")) return unquoteArgument(filename);
    // expand a filename for opening if it begins with "~" or contains an environment variable
    if (strlen(filename) == 0) return filename;
    NSString* nameString = [NSString stringWithUTF8String:filename];
    if([nameString hasPrefix:@"~"]) {
        // So it begins with "~". We can't use stringByExpandingTildeInPath because apps redefine HOME
        NSString* replacement_string;
        if (miniRoot == nil)
            replacement_string = [NSString stringWithCString:(ios_getenv("HOME") ?: "") encoding:NSUTF8StringEncoding];
        else replacement_string = miniRoot;
        if (([nameString hasPrefix:@"~/"]) || ([nameString length] == 1)) {
            NSString* test_string = @"~";
            nameString = [nameString stringByReplacingOccurrencesOfString:test_string withString:replacement_string options:NULL range:NSMakeRange(0, 1)];
        } else {
            // 2b) expand "~something" with the content of userPreference dictionary (to be set by each app)
            NSDictionary *tildeExpansionDictionary = [[NSUserDefaults standardUserDefaults] dictionaryForKey:ios_bookmarkDictionaryName];
            if (tildeExpansionDictionary != nil) {
                NSCharacterSet* separators = [NSCharacterSet characterSetWithCharactersInString:@":/"];
                NSArray<NSString*>* components = [nameString componentsSeparatedByCharactersInSet:separators];
                NSString* name = [components[0] substringFromIndex:1]; // remove the "~"
                NSString* expandedPath = tildeExpansionDictionary[name];
                if (expandedPath != nil) {
                    nameString = [nameString stringByReplacingOccurrencesOfString:components[0] withString:expandedPath options:NULL range:NSMakeRange(0, [components[0] length])];
                }
            }
        }
    }
    bool cannotExpand = false;
    while ([nameString containsString:@"$"] && !cannotExpand) {
        // It has environment variables inside. Work on them one by one.
        // position of first "$" sign:
        NSRange r1 = [nameString rangeOfString:@"$"];
        // position of first "/" after this $ sign:
        NSRange r2 = [nameString rangeOfString:@"/" options:NULL range:NSMakeRange(r1.location + r1.length, [nameString length] - r1.location - r1.length)];
        if (r2.location == NSNotFound)  r2.location = [nameString length];
        
        NSRange  rSub = NSMakeRange(r1.location + r1.length, r2.location - r1.location - r1.length);
        NSString *variable_string = [nameString substringWithRange:rSub];
        const char* variable = ios_getenv([variable_string UTF8String]);
        if (variable) {
            // Okay, so this one exists.
            NSString* replacement_string = [NSString stringWithCString:variable encoding:NSUTF8StringEncoding];
            variable_string = [[NSString stringWithCString:"$" encoding:NSUTF8StringEncoding] stringByAppendingString:variable_string];
            nameString = [nameString stringByReplacingOccurrencesOfString:variable_string withString:replacement_string];
        } else cannotExpand = true; // found a variable we can't expand. stop trying for this fileName
    }
    return [nameString UTF8String];
}



static void initializeCommandList(void)
{
    // Loads command names and where to find them (digital library, function name) from plist dictionaries:
    //
    // Syntax for the dictionaris:
    // key = command name, followed by an array of 4 components:
    // 1st component: name of digital library (will be passed to dlopen(), can be SELF for RTLD_SELF or MAIN for RTLD_MAIN_ONLY)
    // 2nd component: name of function to be called
    // 3rd component: chain sent to getopt (for arguments in autocomplete)
    // 4th component: takes a file/directory as argument
    //
    // Example:
    //    <key>rlogin</key>
    // <array>
    // <string>libnetwork_ios.dylib</string>
    // <string>rlogin_main</string>
    // <string>468EKLNS:X:acde:fFk:l:n:rs:uxy</string>
    // <string>no</string>
    // </array>

    if (commandList != nil) return;
    NSError *error;
    NSString* applicationDirectory = [[NSBundle mainBundle] resourcePath];
    NSString* commandDictionary = [applicationDirectory stringByAppendingPathComponent:@"commandDictionary.plist"];
    NSURL *locationURL = [NSURL fileURLWithPath:commandDictionary isDirectory:NO];
    if ([locationURL checkResourceIsReachableAndReturnError:&error] == NO) { IOS_TRACE(@"%@", [error localizedDescription]); return; }
    NSData* loadedFromFile = [NSData dataWithContentsOfFile:commandDictionary  options:0 error:&error];
    if (!loadedFromFile) { IOS_TRACE(@"%@", [error localizedDescription]); return; }
    commandList = [NSPropertyListSerialization propertyListWithData:loadedFromFile options:NSPropertyListImmutable format:NULL error:&error];
    if (!commandList) { IOS_TRACE(@"%@", [error localizedDescription]); return; }
    // replaces the following command, marked as deprecated in the doc:
    // commandList = [NSDictionary dictionaryWithContentsOfFile:commandDictionary];
    if (sideLoading) {
        // more commands, for sideloaders (commands that won't pass AppStore rules, or with licensing issues):
        NSString* extraCommandsDictionary = [applicationDirectory stringByAppendingPathComponent:@"extraCommandsDictionary.plist"];
        locationURL = [NSURL fileURLWithPath:extraCommandsDictionary isDirectory:NO];
        if ([locationURL checkResourceIsReachableAndReturnError:&error] == NO) { IOS_TRACE(@"%@", [error localizedDescription]); return; }
        NSData* extraLoadedFromFile = [NSData dataWithContentsOfFile:extraCommandsDictionary  options:0 error:&error];
        if (!extraLoadedFromFile) { IOS_TRACE(@"%@", [error localizedDescription]); return; }
        NSDictionary* extraCommandList = [NSPropertyListSerialization propertyListWithData:extraLoadedFromFile options:NSPropertyListImmutable format:NULL error:&error];
        if (!extraCommandList) { IOS_TRACE(@"%@", [error localizedDescription]); return; }
        // merge the two dictionaries:
        NSMutableDictionary *mutableDict = [commandList mutableCopy];
        [mutableDict addEntriesFromDictionary:extraCommandList];
        commandList = [mutableDict copy];
    }
    // Initialize command resolution cache
    if (commandResolutionCache == nil) {
        commandResolutionCache = [[NSMutableDictionary alloc] initWithCapacity:100];
    }
}

int ios_setMiniRoot(NSString* mRoot) {
    BOOL isDir;
    NSFileManager *fileManager = [[NSFileManager alloc] init];

    if (![fileManager fileExistsAtPath:mRoot isDirectory:&isDir]) {
      return 0;
    }

    if (!isDir) {
      return 0;
    }

    // Resolve symlinks without ever changing a running command's cwd.
    char resolved[PATH_MAX];
    if (!realpath(mRoot.fileSystemRepresentation, resolved)) return 0;
    @synchronized (NSFileManager.defaultManager) { miniRoot = @(resolved); }
    if (currentSession) {
        ios_session_write_lock(currentSession);
        strlcpy(currentSession->currentDir, resolved, MAXPATHLEN);
        ios_env_set_session_value(&currentSession->environment, "PWD", resolved);
        strlcpy(currentSession->previousDirectory, resolved, MAXPATHLEN);
        ios_session_write_unlock(currentSession);
    }
    return 1; // mission accomplished
}

// Define default session ID for functions called before explicit session switch
static const void* default_session_id = (const void*)"default_session";

// Called when
int ios_setMiniRootURL(NSURL* mRoot) {
    if (!mRoot.isFileURL || !mRoot.path.isAbsolutePath ||
        strlen(mRoot.path.UTF8String) >= MAXPATHLEN) return 0;

    // Ensure we have a session (create default if needed)
    if (currentSession == NULL) {
        ios_session_manager_init();
        currentSessionRef = ios_session_get_or_create(default_session_id);
        currentSession = ios_session_get_params(currentSessionRef);
        currentSession->context = default_session_id;
        ios_session_clear_cancel(currentSession);
    }

    char resolved[PATH_MAX];
    if (!realpath(mRoot.fileSystemRepresentation, resolved)) return 0;
    ios_session_write_lock(currentSession);
    strcpy(currentSession->localMiniRoot, resolved);
    strcpy(currentSession->previousDirectory, currentSession->currentDir);
    strcpy(currentSession->currentDir, resolved);
    ios_env_set_session_value(&currentSession->environment, "PWD", resolved);
    ios_session_write_unlock(currentSession);

    return 1; // mission accomplished
}

int ios_setAllowedPaths(NSArray<NSString *> *paths) {
    NSMutableArray *canonical = [NSMutableArray array];
    for (NSString *path in paths) {
        char resolved[PATH_MAX];
        if (path.isAbsolutePath && realpath(path.fileSystemRepresentation, resolved))
            [canonical addObject:@(resolved)];
    }
    @synchronized (NSFileManager.defaultManager) { allowedPaths = [canonical copy]; }
    return 1;
}

static BOOL containsPath(NSString *root, NSString *path) {
    return root.length && ([root isEqualToString:@"/"] || [path isEqualToString:root] ||
                           [path hasPrefix:[root stringByAppendingString:@"/"]]);
}

static BOOL allowedPath(NSString *path) {
    NSString *local = currentSession ? @(currentSession->localMiniRoot) : nil;
    @synchronized (NSFileManager.defaultManager) {
        if (!miniRoot && !local.length) return YES;
        if (containsPath(miniRoot, path) || containsPath(local, path)) return YES;
        for (NSString *dir in allowedPaths)
            if (containsPath(dir, path)) return YES;
    }
    return NO;
}

// Best-effort guard for redirections and ported commands. A separate check
// cannot prevent a concurrent rename or mediate third-party filesystem APIs.
bool ios_command_path_allowed(const char *path) {
    if (!path || !*path) { errno = ENOENT; return false; }
    if (!strcmp(path, "/dev/null")) return true;
    @synchronized (NSFileManager.defaultManager) {
        if (!miniRoot && (!currentSession || !currentSession->localMiniRoot[0])) return true;
    }
    char resolved[PATH_MAX];
    if (!realpath(path, resolved)) {
        if (errno != ENOENT) return false;
        // A new file may have no last component yet. Never treat an existing
        // dangling symlink as a new file inside its link's parent directory.
        struct stat info;
        if (!lstat(path, &info)) { errno = EACCES; return false; }
        if (errno != ENOENT) return false;
        char parent[PATH_MAX];
        if (strlcpy(parent, path, sizeof(parent)) >= sizeof(parent)) {
            errno = ENAMETOOLONG;
            return false;
        }
        char *slash = strrchr(parent, '/');
        if (slash) slash[slash == parent] = 0;
        if (!realpath(slash ? parent : ".", resolved)) return false;
    }
    if (allowedPath(@(resolved))) return true;
    errno = EACCES;
    return false;
}

int ios_command_open(const char *path, int flags, ...) {
    if (!ios_command_path_allowed(path)) return -1;
    if (!(flags & O_CREAT)) return open(path, flags);
    va_list ap;
    va_start(ap, flags);
    int mode = va_arg(ap, int);
    va_end(ap);
    return open(path, flags, mode);
}

FILE *ios_command_fopen(const char *path, const char *mode) {
    return ios_command_path_allowed(path) ? fopen(path, mode) : NULL;
}

// A host-side cd only selects the directory for future commands. Changes
// from inside a native command must also take effect for its relative I/O.
static int changeSessionDirectory(NSString *path, bool physical) {
    if (!currentSession || !path.length) { errno = ENOENT; return -1; }
    if (!path.isAbsolutePath) {
        ios_session_read_lock(currentSession);
        path = [@(currentSession->currentDir) stringByAppendingPathComponent:path];
        ios_session_read_unlock(currentSession);
    }
    char resolved[PATH_MAX];
    if (!realpath(path.fileSystemRepresentation, resolved)) return -1;
    struct stat info;
    if (stat(resolved, &info) != 0) return -1;
    if (!S_ISDIR(info.st_mode)) { errno = ENOTDIR; return -1; }
    if (!allowedPath(@(resolved)) || access(resolved, X_OK) != 0) {
        errno = EACCES;
        return -1;
    }
    if (physical) {
        pthread_mutex_lock(&cwdMutex);
        bool owned = cwdOwner == currentSession;
        bool changed = owned && [NSFileManager.defaultManager changeCurrentDirectoryPath:@(resolved)];
        pthread_mutex_unlock(&cwdMutex);
        if (!changed) { errno = owned ? EACCES : EBUSY; return -1; }
    }
    ios_session_write_lock(currentSession);
    if (strcmp(currentSession->currentDir, resolved)) {
        strlcpy(currentSession->previousDirectory, currentSession->currentDir, MAXPATHLEN);
        strlcpy(currentSession->currentDir, resolved, MAXPATHLEN);
        ios_env_set_session_value(&currentSession->environment, "PWD", resolved);
    }
    ios_session_write_unlock(currentSession);
    if (physical) ios_setenv("PWD", resolved, 1);
    return 0;
}

int chdir(const char *path) {
    return changeSessionDirectory(@(path), is_command_thread);
}

int ios_fchdir(int fd) {
    char path[PATH_MAX];
    if (fcntl(fd, F_GETPATH, path) < 0) return -1;
    return chdir(path);
}

int ios_fchdir_nolock(int fd) {
    return ios_fchdir(fd);
}

int too_many_scripts(int argc, char** argv) {
    // Call an actual command in order to go through run_function / cleanup_function
    // But not something as hardcore as causing a "Command not found" error:
    if (currentSession->global_errno == 0) {
        return 0; // show the warning only once for PythonNum commands stored:
    }
    fprintf(thread_stderr, "Too many instances of this command are already running. Please quit some of them or wait for them to end.\n");
    IOS_TRACE(@"%s: command not found\n", argv[0]);
    return currentSession->global_errno;
}

int command_not_found(int argc, char** argv) {
    // Call an actual command in order to go through run_function / cleanup_function
    fprintf(thread_stderr, "%s: command not found\n", argv[0]);
    IOS_TRACE(@"%s: command not found\n", argv[0]);
    currentSession->global_errno = 127;
    return 127;
    // TODO: this should also raise an exception, for python scripts
}

int xcode_select(int argc, char** argv) {
    // Replacement for xcode-select so config.guess scripts work
    currentSession->global_errno = 1;
    errno = 1;
    return 1;
}

int sw_vers(int argc, char** argv) {
    // Small command to make tlmgr happy
    // tlmgr calls "sw_vers -productVersion". We return the latest OSX version, for simplicity
    fprintf(thread_stdout, "11.5.2");
    fflush(thread_stdout);
    return 0;
}


int cd_main(int argc, char** argv) {
    if (currentSession == NULL) {
      return 1;
    }
    NSString *newDir;
    if (argc > 1) {
        newDir = @(argv[1]);
        if (strcmp(argv[1], "-") == 0) {
            // "cd -" option to pop back to previous directory
            newDir = @(currentSession->previousDirectory);
        }
        newDir = pathJoin(@(currentSession->currentDir), newDir);
        // Store directory usage for autocomplete:
        // It should not be a dictionary. NSArray? NSMutableArray?
        // Need to store directoryname + number of times = sounds a lot like a Swift dictionary.
        // But not Objective-C? Weird.
        // Do it in Swift (new dictionary each time), then store it, then move to Objective-C?
        void (*function)(NSString*) = NULL;
        function = dlsym(RTLD_MAIN_ONLY, "storeDirectoryUsed");
        if (function == NULL) {
            // more extensive search, but more expensive too.
            function = dlsym(RTLD_DEFAULT, "storeDirectoryUsed");
        }
        if (function != NULL) {
            NSString *key = @(ios_getBookmarkedVersion(newDir.UTF8String));
            function(key);
        }
    } else {
        newDir = miniRoot ?: NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).lastObject;
    }
    if (changeSessionDirectory(newDir, is_command_thread) != 0) {
        fprintf(thread_stderr, "cd: %s: %s\n", newDir.UTF8String, strerror(errno));
        return 1;
    }
    return 0;
}

NSString* getoptString(NSString* commandName) {
    if (commandList == nil) initializeCommandList();
    NSArray* commandStructure = [commandList objectForKey: commandName];
    if (commandStructure != nil) return commandStructure[2];
    else return @"";
}

NSString* operatesOn(NSString* commandName) {
    if (commandList == nil) initializeCommandList();
    NSArray* commandStructure = [commandList objectForKey: commandName];
    if (commandStructure != nil) return commandStructure[3];
    else return @"";
}


int ios_executable(const char* inputCmd) {
    // returns 1 if this is one of the commands we define in ios_system, 0 otherwise
    if (commandList == nil) initializeCommandList();
    // Take basename in case someone put a path before:
    char commandName[MAXPATHLEN];
    if (basename_r(inputCmd, commandName) == NULL) return 0;
    NSArray* valuesFromDict = [commandList objectForKey: [NSString stringWithCString:commandName encoding:NSUTF8StringEncoding]];
    // we could dlopen() here, but that would defeat the purpose
    if (valuesFromDict == nil) return 0;
    else return 1;
}

// Where to direct input/output of the next thread:
static __thread FILE* child_stdin = NULL;
static __thread FILE* child_stdout = NULL;
static __thread FILE* child_stderr = NULL;

FILE* ios_popen(const char* inputCmd, const char* type) {
    if (!inputCmd || !type || (*type != 'w' && *type != 'r')) {
        errno = EINVAL;
        return NULL;
    }
    while (*inputCmd == ' ') inputCmd++;
    ios_buffered_pipe_t *pipe = ios_pipe_create_default();
    if (!pipe) return NULL;

    // Each FILE owns one reference. Drop the creator's reference once, even
    // if opening the second endpoint or starting the child fails.
    FILE *reader = ios_pipe_fdopen_read(pipe);
    FILE *writer = ios_pipe_fdopen_write(pipe);
    ios_pipe_destroy(pipe);
    if (!reader || !writer) {
        if (reader) fclose(reader);
        if (writer) fclose(writer);
        return NULL;
    }
    FILE **child = *type == 'r' ? &child_stdout : &child_stdin;
    FILE *caller = *type == 'r' ? reader : writer;
    *child = *type == 'r' ? writer : reader;
    int result = ios_system(inputCmd);
    // Dispatch clears the slot when it takes ownership.
    if (*child) {
        fclose(*child);
        *child = NULL;
    }
    if (result) {
        fclose(caller);
        return NULL;
    }
    return caller;
}

char *strstrquoted(char *text, char *token) {
    return ios_shell_find(text, token);
}

// Legacy sh_main takes a shell command followed by literal arguments.
static char *concatenateArgv(char *const argv[]) {
    if (!argv[0]) return NULL;
    NSMutableString *command = [NSMutableString stringWithUTF8String:argv[0]];
    for (int i = 1; argv[i]; i++) {
        NSString *word = [NSString stringWithUTF8String:argv[i]];
        if (!word) return NULL;
        [command appendFormat:@" '%@'", [word stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"
                                                                            options:NSLiteralSearch range:NSMakeRange(0, word.length)]];
    }
    return command ? strdup(command.UTF8String) : NULL;
}

int pbpaste(int argc, char** argv) {
    if (argc == 1) {
        // We can paste strings and URLs.
        if ([UIPasteboard generalPasteboard].hasStrings) {
            fprintf(thread_stdout, "%s", [[UIPasteboard generalPasteboard].string UTF8String]);
            if (![[UIPasteboard generalPasteboard].string hasSuffix:@"\n"]) fprintf(thread_stdout, "\n");
            return 0;
        }
        if ([UIPasteboard generalPasteboard].hasURLs) {
            fprintf(thread_stdout, "%s\n", [[[UIPasteboard generalPasteboard].URL absoluteString] UTF8String]);
            return 0;
        }
    } else {
        fprintf(thread_stderr, "Usage: pbpaste\nPastes the content of the copy buffer (strings or urls).");
    }
    return 1;
}


int pbcopy(int argc, char** argv) {
    if (argc == 1) {
        // no arguments, listen to stdin
        const int bufsize = 1024;
        char buffer[bufsize];
        NSMutableData* data = [[NSMutableData alloc] init];

        ssize_t count = 0;
        while ((count = read(fileno(thread_stdin), buffer, bufsize-1)) > 0) {
            [data appendBytes:buffer length:count];
        }

        // count == 0: EOF, count < 0: error/cancellation (EBADF, EINTR)
        if (count < 0) {
            return 1;  // Cancelled or error — don't touch pasteboard
        }

        NSString* result = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];

        if (!result) {
            return 1;
        }

        [UIPasteboard generalPasteboard].string = result;
    } else {
        if ((argv[1][0] == '-') && ((strcmp(argv[1], "-h") == 0) || (strcmp(argv[1], "--help") == 0))) {
            fprintf(thread_stderr, "Usage: pbcopy arguments\ncommand > pbcopy\nCopies either its arguments or input to the copy buffer.");
            return 0;
        }
        // threre are arguments, concatenate and paste:
        char* cmd = concatenateArgv(argv + 1);
        [UIPasteboard generalPasteboard].string = @(cmd);
        free(cmd);
    }
    return 0;
}

int true_main(int argc, char** argv) {
    return 0;
}
int type_main(int argc, char** argv) {
    // Minimalist implementation of type to keep make happy
    if (argc < 2) { return 1; }
    fprintf(thread_stdout, "%s is %s\n", argv[1], argv[1]);
    return 0;
}

int alias_main(int argc, char** argv) {
    // Syntax: alias command="new command" or alias command "new command" (both must work)
    // alias -h or alias --help: print help
    // alias (no arguments): print list of aliases
    // alias (single argument): print corresponding alias
    NSString* usage = @"usage: alias command new command\n\talias command=new command\n\t!^ = first argument\n\t!* = all arguments";
    NSMutableDictionary *aliases = sessionAliases();
    NSDictionary *aliasDictionary;
    @synchronized (aliases) {
        aliasDictionary = [aliases copy];
    }
    if (argc <= 1) {
        // no arguments: print list of aliases
        for (NSString* command in aliasDictionary) {
            NSArray<NSString*>* aliasArray = aliasDictionary[command];
            fprintf(thread_stdout, "%s\t", command.UTF8String);
            fprintf(thread_stdout, "%s", aliasArray[0].UTF8String);
            if ([aliasArray[2] isEqualToString: @"afterFirst"]) {
                fprintf(thread_stdout, " !^ %s", aliasArray[1].UTF8String);
            } else if ([aliasArray[2] isEqualToString: @"afterLast"]) {
                fprintf(thread_stdout, " !* %s", aliasArray[1].UTF8String);
            }
            fprintf(thread_stdout, "\n");
        }
        return 0;
    }
    if (argv[1][0] == '-') {
        if ((strncmp(argv[1], "-h", 2) != 0) && (strncmp(argv[1], "--help", 6) != 0)) {
            fprintf(thread_stderr, "alias: unrecognized option %s\n", argv[1]);
        }
        fprintf(thread_stderr, "%s\n", usage.UTF8String);
        return 0;
    }
    char* equalSign = strchr(argv[1], '=');
    NSString* command = nil;
    if ((equalSign == NULL) && (argc == 2)) {
        // single command, show alias:
        command =  [NSString stringWithCString:argv[1] encoding:NSUTF8StringEncoding];
        IOS_TRACE(@"Extracting alias for command %s = %@.", argv[1], command);
        NSArray<NSString*>* aliasArray = aliasDictionary[command];
        if (aliasArray == nil) { return 0; }
        fprintf(thread_stdout, "%s", aliasArray[0].UTF8String);
        if ([aliasArray[2] isEqualToString: @"afterFirst"]) {
            fprintf(thread_stdout, " !^ %s", aliasArray[1].UTF8String);
        } else if ([aliasArray[2] isEqualToString: @"afterLast"]) {
            fprintf(thread_stdout, " !* %s  ", aliasArray[1].UTF8String);
        }
        fprintf(thread_stdout, "\n");
        return 0;
    }
    NSMutableArray<NSString *> *commandArray = [[NSMutableArray alloc] init];
    if (equalSign != NULL) {
        // There is an equal sign in the second argument. Split into alias / command:
        equalSign[0] = 0;
        char* alias = equalSign + 1;
        command =  [NSString stringWithCString:argv[1] encoding:NSUTF8StringEncoding];
        commandArray[0] = [NSString stringWithCString:alias encoding:NSUTF8StringEncoding];;
    } else {
        command =  [NSString stringWithCString:argv[1] encoding:NSUTF8StringEncoding];
    }
    if (argc >= 3) {
        // We keep the benefit of the parsing that was already done:
        for (int i = 0; i < argc - 2; i++) {
            [commandArray addObject: [NSString stringWithCString:argv[i + 2] encoding:NSUTF8StringEncoding]];
        }
    }
    if ((command == nil) || (commandArray == nil) || (commandArray.count == 0)) {
        // Something went wrong
        return 1;
    }
    if ((equalSign != NULL) || (commandArray.count == 1)) {
        // If there was an equal sign, so there might be some extra quotes:
        // Observed decomposition with equal sign: "ll=\"ls" + "-l\""
        // If there is a single command, we separate it as well: alias ls "ls -l"
        if ([commandArray[0] hasPrefix:@"\""] && [[commandArray lastObject] hasSuffix:@"\""]) {
            commandArray[0] = [commandArray[0] substringFromIndex:1];
            commandArray[commandArray.count - 1] = [[commandArray lastObject] substringToIndex:[[commandArray lastObject] length] -1];
        } else if ([commandArray[0] hasPrefix:@"'"] && [[commandArray lastObject] hasSuffix:@"'"]) {
            commandArray[0] = [commandArray[0] substringFromIndex:1];
            commandArray[commandArray.count - 1] = [[commandArray lastObject] substringToIndex:[[commandArray lastObject] length] -1];
        }
    }
    if (commandArray.count == 1) {
        char* aliasCommandCString = strdup(commandArray[0].UTF8String);
        char* pointerToFree = aliasCommandCString;
        char* nextSpace = strstrquoted(aliasCommandCString, " ");
        int i = 0;
        while (nextSpace != NULL) {
            *nextSpace = 0;
            commandArray[i] = [NSString stringWithCString:aliasCommandCString encoding:NSUTF8StringEncoding];
            // IOS_TRACE(@"Adding %s to array.", aliasCommandCString);
            aliasCommandCString = nextSpace + 1;
            if (*aliasCommandCString == 0) {
                break;
            }
            nextSpace = strstrquoted(aliasCommandCString, " ");
            i += 1;
        }
        if (*aliasCommandCString != 0) {
            // IOS_TRACE(@"Adding %s to array.", aliasCommandCString);
            commandArray[i] = [NSString stringWithCString:aliasCommandCString encoding:NSUTF8StringEncoding];
        }
        free(pointerToFree);
    }
    NSString* before = @"";
    NSString* after = @"";
    NSString* position = @"";
    if (([commandArray containsObject:@"!^"]) && ([commandArray containsObject:@"!*"])) {
        fprintf(thread_stderr, "alias: can't pecify both !^ and !*, sorry.\n", argv[1]);
        return 1;
    } else if ([commandArray containsObject:@"!^"]) {
        position = @"afterFirst";
        bool foundMarker = false;
        for (NSString* component in commandArray) {
            if ([component isEqualToString: @"!^"]) { foundMarker = true; continue; }
            if (!foundMarker) {
                before = [before stringByAppendingString: component];
                before = [before stringByAppendingString: @" "];
            } else {
                after = [after stringByAppendingString: component];
                after = [after stringByAppendingString: @" "];
            }
        }
    } else if ([commandArray containsObject:@"!*"]) {
        position = @"afterLast";
        bool foundMarker = false;
        for (NSString* component in commandArray) {
            if ([component isEqualToString:@"!*"]) {
                foundMarker = true;
                continue;
            }
            if (!foundMarker) {
                before = [before stringByAppendingString: component];
                before = [before stringByAppendingString: @" "];
            } else {
                after = [after stringByAppendingString: component];
                after = [after stringByAppendingString: @" "];
            }
        }
    } else {
        for (NSString* component in commandArray) {
            before = [before stringByAppendingString: component];
            before = [before stringByAppendingString: @" "];
        }
    }
    before = [before stringByTrimmingCharactersInSet: [NSCharacterSet whitespaceCharacterSet]];
    after = [after stringByTrimmingCharactersInSet: [NSCharacterSet whitespaceCharacterSet]];
    NSArray<NSString *> *result = @[before, after, position];
    @synchronized (aliases) { aliases[command] = result; }
    return 0;
}

NSString* aliasedCommand(NSString* command) {
    if ([command hasPrefix:@"\\"]) {
        // \command = cancel aliasing
        return [command substringFromIndex:1];
    }
    NSArray<NSString*>* aliasArray = lookupAlias(command);
    if (aliasArray == nil) {
        return command;
    }
    NSString* result = aliasArray[0];
    if ([aliasArray[2] isEqualToString: @"afterFirst"]) {
        result = [[result stringByAppendingString:@" !^ "] stringByAppendingString: aliasArray[1]];
    } else if ([aliasArray[2] isEqualToString: @"afterLast"]) {
        result = [[result stringByAppendingString:@" !* "] stringByAppendingString: aliasArray[1]];
    }
    return result;
}

int unalias_main(int argc, char** argv) {
    NSString* usage = @"usage: unalias [command|-a]";
    NSMutableDictionary *aliasDictionary = sessionAliases();
    if ((argc == 1) || ((argv[1][0] == '-') && (strncmp(argv[1], "-a", 2) != 0))) {
        fprintf(thread_stderr, "%s\n", usage.UTF8String);
        return 0;
    }
    if (strncmp(argv[1], "-a", 2) == 0) {
        @synchronized (aliasDictionary) { [aliasDictionary removeAllObjects]; }
        return 0;
    }
    for (int i = 1; i < argc; i++) {
        NSString* command =  [NSString stringWithCString:argv[i] encoding:NSUTF8StringEncoding];
        @synchronized (aliasDictionary) { [aliasDictionary removeObjectForKey: command]; }
    }
    return 0;
}

// Auxiliary function for sh_main. Given a string of characters (command1 && command2),
// split it into the sub commands and execute each of them in sequence:
static int splitCommandAndExecute(char* command) {
    // Remember to use fork / waitpid to wait for the commands to finish
    if (command == NULL) return 0;
    char* maxPointer = command + strlen(command);
    int returnValue = 0;
    while (command[0] != 0) {
        // IOS_TRACE(@"stdout %x \n", fileno(thread_stdout));
        // IOS_TRACE(@"stderr %x \n", fileno(thread_stderr));
        char* nextAnd = strstrquoted(command, "&&");
        char* nextOr = strstrquoted(command, "||");
        if ((nextAnd == NULL) && (nextOr == NULL)) {
            // Only one command left
            pid_t pid = ios_fork();
            returnValue = ios_system(command);
            IOS_TRACE(@"Started command, stored last_thread= %x pid: %d", currentSession->lastThreadId, pid);
            ios_waitpid(pid);
            break;
        }
        long nextCommandPosition = 0;
        bool andNextCommand = false;
        if (nextAnd != NULL) {
            nextCommandPosition = nextAnd - command;
            andNextCommand = true;
        }
        if (nextOr != NULL) {
            if (nextOr - command < nextCommandPosition) {
                nextCommandPosition = nextOr - command;
                andNextCommand = false;
            }
        }
        command[nextCommandPosition] = 0; // terminate string
        pid_t pid = ios_fork();
        returnValue = ios_system(command);
        IOS_TRACE(@"Started command (2), stored last_thread= %x", currentSession->lastThreadId);
        ios_waitpid(pid);
        if (andNextCommand && (returnValue != 0)) {
            // && + the command returned error, we return:
            break;
        } else if (!andNextCommand && (returnValue == 0)) {
            // || + the command worked, we return:
            break;
        }
        command += (nextCommandPosition + 2); // char after "&&" or "||"
        while ((command[0] == ' ') && (command < maxPointer)) command++; // skip spaces
        if (command > maxPointer) return 0; // happens if the command ends with && or ||
    }
    return returnValue;
}

sessionParameters* parentSession = NULL;

// TODO: we *do* have multiple sh sessions running. We will need some way to make this safe.
//
NSString* parentDir;
int sh_main(int argc, char** argv) {
    // NOT an actual shell.
    // for commands that call other commands as "sh -c command" or "sh -c command1 && command2"
    // IOS_TRACE(@"sh_main, stdout %d \n", fileno(thread_stdout));
    // IOS_TRACE(@"sh_main, stderr %d \n", fileno(thread_stderr));
    if ((argc < 2) || (strncmp(argv[1], "-h", 2) == 0)) {
        fprintf(thread_stderr, "Not an actual shell. sh is provided for compatibility with commands that call other commands.\n");
        fprintf(thread_stderr, "Usage: sh [-flags] [VAR=value] command: executes command (all flags are ignored, environment variable VAR is set to value).\n");
        fprintf(thread_stderr, "       sh [-flags] command1 && command2 [&& command3 && ...]: executes the commands, in order, until one returns error.\n");
        fprintf(thread_stderr, "       sh [-flags] command1 || command2 [|| command3 || ...]: executes the commands, in order, until one returns OK.\n");
        argv[0][0] = 'h'; // prevent termination in cleanup_function
        return 0;
    }
    char** command = argv + 1; // skip past "sh"
    while ((command[0] != NULL) && (command[0][0] == '-')) { command++; } // skip past all flags
    // Anything after "sh" that contains an equal sign must be an environment variable. Pass it to ios_setenv.
    while (command[0] != NULL) {
        char* position = strstrquoted(command[0],"=");
        if (position == NULL) { break; }
        char* firstSpace = strstrquoted(command[0]," ");
        if ((firstSpace!=NULL) && (firstSpace < position)) { break; }
        firstSpace = strstrquoted(position," ");
        if (firstSpace != NULL) { *firstSpace = 0; }
        *position = 0;
        ios_setenv(command[0], position+1, 1);
        if (firstSpace != NULL) {
            command[0] = firstSpace + 1;
        }
        else { command++; }
    }
    if (command[0] == NULL) {
        argv[0][0] = 'h'; // prevent termination in cleanup_function
        return 0;
    }
    // Did we redirect output? (most of the time, yes)
    if ((fileno(currentSession->stdout) == fileno(thread_stdout)) ||
        (fileno(currentSession->stderr) == fileno(thread_stderr)) ||
        (fileno(currentSession->stdout) == fileno(thread_stderr))) {
        IOS_TRACE(@"prevent termination in cleanup_function");
        argv[0][0] = 'h'; // prevent termination in cleanup_function
    }
    // If there is a single command (no && or ||), no need to create a new session.
    int i = 0;
    while ((command[i] != NULL) && (strstrquoted(command[i], "&&") == NULL) && (strstrquoted(command[i], "||") == NULL)) i++;
    if (command[i] == NULL) {
        // Just one command:
        char* newCommand = concatenateArgv(command);
        // Only one command left
        argv[0][0] = 'h';  // prevent termination?
        pid_t pid = ios_fork();
        int returnValue = ios_system(newCommand);
        ios_waitpid(pid);
        free(newCommand);
        return returnValue;
    }
    // If we reach this point, we have multiple commands to execute.
    // Store current sesssion, create a new session specific for this, execute commands

    // Check if sh_session is already running (thread-safe)
    ios_session_manager_init();
    ios_session_ref_t* sh_session_ref = ios_session_get(sh_session);
    if (sh_session_ref != NULL) {
        sessionParameters* runningShellSession = ios_session_get_params(sh_session_ref);

        ios_session_read_lock(runningShellSession);
        pthread_t last_thread = runningShellSession->lastThreadId;
        ios_session_read_unlock(runningShellSession);

        if ((last_thread != 0) && (last_thread != pthread_self())) {
            fprintf(thread_stderr, "Sorry, you cannot run sh while another sh command is running\n");
            IOS_TRACE(@"There is another sh session running: last_thread= %x", last_thread);
            ios_session_release(sh_session_ref);
            argv[0][0] = 'h'; // prevent termination in cleanup_function
            return 1;
        } else {
            IOS_TRACE(@"There is another sh session running: last_thread= %x us= %x. Continuing.", last_thread, pthread_self());
        }

        ios_session_release(sh_session_ref);
    }
    NSFileManager *fileManager = [[NSFileManager alloc] init];
    IOS_TRACE(@"parentSession = %x currentSession = %x currentDir = %s\n", parentSession, currentSession, [fileManager currentDirectoryPath].UTF8String);
    if (currentSession->context == sh_session) {
        IOS_TRACE(@"We cannot have a sh command starting a sh command");
        return 1; // We cannot have a sh command starting a sh command.
    }
    if (parentSession == NULL) {
        parentSession = currentSession;
        parentDir = [fileManager currentDirectoryPath];
    }
    ios_switchSession(sh_session); // create a new session
    // IOS_TRACE(@"after switchSession, currentDir = %s\n", [fileManager currentDirectoryPath].UTF8String);
    currentSession->isMainThread = false;
    currentSession->context = sh_session;
    currentSession->stdin = thread_stdin;
    currentSession->stdout = thread_stdout;
    currentSession->stderr = thread_stderr;
    currentSession->current_command_root_thread = NULL;
    currentSession->lastThreadId = NULL;
    currentSession->mainThreadId = parentSession->mainThreadId;
    // Need to loop twice: over each argument, and inside each argument.
    // &&: keep computing until one command is in error
    // ||: keep computing until one command is not in error
    // Remember to use fork / waitpid to wait for the commands to finish
    int returnValue = 0;
    while (command[0] != NULL) {
        int i = 0;
        while ((command[i] != NULL) && (strcmp(command[i], "&&") != 0) && (strcmp(command[i], "||") != 0)) i++;
        if (command[i] == NULL) {
            char* lastCommand = concatenateArgv(command);
            returnValue = splitCommandAndExecute(lastCommand);
            free(lastCommand);
            break;
        }
        bool andNextCommand = (strcmp(command[i], "&&") == 0); // should we continue?
        command[i] = NULL;
        char* newCommand = concatenateArgv(command);
        returnValue = splitCommandAndExecute(newCommand);
        free(newCommand);
        if (andNextCommand && (returnValue != 0)) {
            // && + the command returned error, we return:
            break;
        } else if (!andNextCommand && (returnValue == 0)) {
            // || + the command worked, we return:
            break;
        }
        command += (i+1);
    }
    // IOS_TRACE(@"Closing shell session; last_thread= %x root= %x", currentSession->lastThreadId, currentSession->current_command_root_thread);
    if (![parentDir isEqualToString:[fileManager currentDirectoryPath]]) {
        // IOS_TRACE(@"Reset current Dir to= %s instead of %s", parentDir.UTF8String, [fileManager currentDirectoryPath].UTF8String);
        [fileManager changeCurrentDirectoryPath:parentDir];
    }
    ios_closeSession(sh_session);
    currentSession = parentSession;
    parentSession = NULL;
    return returnValue;
}


static int ios_run_command(const char *inputCmd, char *const literalArgv[]);

int ios_execv(const char *path, char *const argv[]) {
    // execvp (including find -exec) already has argument boundaries.
    // Never feed filenames or the executable name back through the shell.
    if (!argv || !argv[0]) return -1;
    return ios_run_command(argv[0], argv);
}

int ios_execve(const char *path, char* const argv[], char* envp[]) {
    ios_env_t *saved = ios_env_local();
    if (ios_env_replace(envp) < 0) {
        ios_env_release(saved);
        return -1;
    }
    int status = ios_execv(path, argv);
    ios_env_use(saved);
    return status;
}

extern char** environmentVariables(pid_t pid);
NSArray* environmentAsArray(void) {
    char** env_pid = environmentVariables(ios_currentPid());
    NSMutableArray<NSString*> *dictionary = [[NSMutableArray alloc]init];
    for (int i = 0; env_pid[i]; ++i) {
        NSString *entry = [NSString stringWithUTF8String:env_pid[i]];
        if (entry) [dictionary addObject:entry];
    }
    return [dictionary copy];
}

pthread_t ios_getLastThreadId(void) {
    if (!currentSession) return nil;
    return (currentSession->lastThreadId);
}

/*
 * Public domain dup2() lookalike
 * by Curtis Jackson @ AT&T Technologies, Burlington, NC
 * electronic address:  burl!rcj
 * Edited for iOS by N. Holzschuch.
 * The idea is that dup2(fd, [012]) is usually called between fork and exec.
 *
 * dup2 performs the following functions:
 *
 * Check to make sure that fd1 is a valid open file descriptor.
 * Check to see if fd2 is already open; if so, close it.
 * Duplicate fd1 onto fd2; checking to make sure fd2 is a valid fd.
 * Return fd2 if all went well; return BADEXIT otherwise.
 */

int ios_dup2(int fd1, int fd2)
{
    IOS_TRACE(@"ios_dup2: %d %d", fd1, fd2);
    // iOS specifics: trying to access stdin/stdout/stderr?
    if (fd1 < 3) {
        // specific cases like dup2(STDOUT_FILENO, STDERR_FILENO)
        FILE* stream1 = NULL;
        switch (fd1) {
            case 0: stream1 = child_stdin; break;
            case 1: stream1 = child_stdout; break;
            case 2: stream1 = child_stderr; break;
        }
        switch (fd2) {
            case 0:
                if (stream1 != NULL) {
                    child_stdin = stream1; return fd2;
                } else break;
            case 1:
                if (stream1 != NULL) {
                    child_stdout = stream1; return fd2;
                } else break;
            case 2:
                if (stream1 != NULL) {
                    child_stderr = stream1; return fd2;
                } else break;
        }
    }
    // We can have fileno(thread_stdin) == 1. Most likely fd2 == 1 means stdout in that case.
    if (fd2 == 0) {
        child_stdin = fdopen(fd1, "rb");
    } else if (fd2 == 1) {
        child_stdout = fdopen(fd1, "wb");
    } else if (fd2 == 2) {
        if ((child_stdout != NULL) && (fileno(child_stdout) == fd1)) child_stderr = child_stdout;
        if ((thread_stdout != NULL) && (fileno(thread_stdout) == fd1)) child_stderr = child_stdout;
        else if (fd1 == 1) {
            child_stderr = thread_stdout;
        } else child_stderr = fdopen(fd1, "wb");
    } else if (thread_stdin != NULL && fd2 == fileno(thread_stdin)) {
        child_stdin = fdopen(fd1, "rb");
    } else if (thread_stdout != NULL && fd2 == fileno(thread_stdout)) {
        child_stdout = fdopen(fd1, "wb");
    } else if (thread_stderr != NULL && fd2 == fileno(thread_stderr)) {
        if ((child_stdout != NULL) && (fileno(child_stdout) == fd1)) child_stderr = child_stdout;
        else child_stderr = fdopen(fd1, "wb");
    }
    else if (fd1 != fd2) {
        if (fcntl(fd1, F_GETFL) < 0)
            return -1;
        if (fcntl(fd2, F_GETFL) >= 0)
            close(fd2);
        if (fcntl(fd1, F_DUPFD, fd2) < 0)
            return -1;
    }
    return fd2;
}

/* Normally, a command that wants to send output to different streams calls dup2, then fork and exec.
   ios_system() is ready for that. Sometimes, command (eg in dash) just call dup2 and expect the
   output to be redirected. This function sends the result of dup2 to stdin, stdout, stderr and stores
   the previous streams so they can be restored later.
 */

void ios_activateChildStreams(FILE** old_stdin, FILE** old_stdout,  FILE ** old_stderr) {
    if (child_stdin != NULL) {
        *old_stdin = thread_stdin;
        thread_stdin = child_stdin;
        child_stdin = NULL;
    }
    if (child_stdout != NULL) {
        *old_stdout = thread_stdout;
        thread_stdout = child_stdout;
        child_stdout = NULL;
    }
    if (child_stderr != NULL) {
        *old_stderr = thread_stderr;
        thread_stderr = child_stderr;
        child_stderr = NULL;
    }
}

int ios_kill(void)
{
    if (currentSession == NULL) return ESRCH;
    if (currentSession->current_command_root_thread > 0) {
        int result = ios_session_request_cancel(currentSession);

        return (result == 0) ? 0 : ESRCH;
    }
    // No process running
    return ESRCH;
}

// Kill command in a specific session (thread-safe, works from any thread)
int ios_kill_session(const void* sessionId) {
    // Get the session (increments ref count)
    ios_session_ref_t* sessionRef = ios_session_get(sessionId);
    if (sessionRef == NULL) {
        return ESRCH;  // Session not found
    }

    sessionParameters* session = ios_session_get_params(sessionRef);
    int result = ESRCH;

    // Read lock to access current_command_root_thread
    ios_session_read_lock(session);

    if (session->current_command_root_thread > 0) {
        result = ios_session_request_cancel(session);

    }

    ios_session_read_unlock(session);
    ios_session_release(sessionRef);

    return result;
}

extern pthread_t ios_getThreadId(pid_t pid);
int ios_killpid(pid_t pid, int sig) {
    if (ios_getThreadId(pid) > 0) {
        return pthread_kill(ios_getThreadId(pid), sig);
    }
    return 0;
}

void ios_switchSession(const void* sessionId) {
    // Thread-safe session switching using new session manager

    // Check if we're already in the correct session (fast path)
    if ((currentSession != nil) && (parentSession != nil)) {
        if ((currentSession->context == sh_session) && (parentSession->context == sessionId)) {
            // If we are running a sh_session inside the requested sessionId, there is no need to change:
            return;
        }
    }

    if ((currentSession != nil) && (currentSession->context != NULL) && (currentSession->context == sessionId)) {
        // Already inside this session: do nothing
        return;
    }

    // Release current session reference if we have one
    if (currentSessionRef != NULL) {
        ios_session_release(currentSessionRef);
        currentSessionRef = NULL;
        currentSession = NULL;
    }

    // Initialize session manager (idempotent, thread-safe)
    ios_session_manager_init();

    // Get or create the requested session (thread-safe, returns with ref count incremented)
    currentSessionRef = ios_session_get_or_create(sessionId);
    if (currentSessionRef == NULL) {
        IOS_TRACE(@"[ios_system] Error: Failed to get or create session");
        return;
    }

    // Extract session parameters pointer
    currentSession = ios_session_get_params(currentSessionRef);

    // Update session context if not already set
    if (currentSession->context == NULL) {
        currentSession->context = sessionId;
    }

    // Switching a session selects logical state only. acquireCwd installs
    // the directory once the previous session's last worker has finished.

    // Update standard streams to session defaults (if they're not custom streams)
    // Note: This behavior mirrors original code, though it seems questionable
    if (currentSession->stdin == stdin && thread_stdin == NULL) {
        currentSession->stdin = stdin;
    }
    if (currentSession->stdout == stdout && thread_stdout == NULL) {
        currentSession->stdout = stdout;
    }
    if (currentSession->stderr == stderr && thread_stderr == NULL) {
        currentSession->stderr = stderr;
    }
}

void ios_setDirectoryURL(NSURL *url) {
    if (url.isFileURL) changeSessionDirectory(url.path, false);
}

void ios_closeSession(const void* sessionId) {
    // Delete information associated with session (thread-safe)
    ios_session_manager_init();

    // Release current session reference if it's the one being closed
    if (currentSessionRef != NULL && currentSession != NULL && currentSession->context == sessionId) {
        ios_session_release(currentSessionRef);
        currentSessionRef = NULL;
        currentSession = NULL;
    }

    // Mark session for deletion (will be deleted when all references released)
    ios_session_delete(sessionId);
}

void ios_releaseCurrentSession(void) {
    if (currentSessionRef != NULL) {
        ios_session_release(currentSessionRef);
        currentSessionRef = NULL;
    }
    currentSession = NULL;
    thread_context = NULL;
}

int ios_isatty(int fd) {
    if (currentSession == NULL) return 0;
    // 2 possibilities: 0, 1, 2 (classical) or fileno(thread_stdout)
    if (thread_stdin != NULL) {
        if ((fd == STDIN_FILENO) || (fd == fileno(currentSession->stdin)) || (fd == fileno(thread_stdin)))
            return (fileno(thread_stdin) == fileno(currentSession->stdin));
    }
    if (thread_stdout != NULL) {
        if ((fd == STDOUT_FILENO) || (fd == fileno(currentSession->stdout)) || (fd == fileno(thread_stdout))) {
            return (fileno(thread_stdout) == fileno(currentSession->stdout));
        }
    }
    if (thread_stderr != NULL) {
        if ((fd == STDERR_FILENO) || (fd == fileno(currentSession->stderr)) || (fd == fileno(thread_stderr)))
            return (fileno(thread_stderr) == fileno(currentSession->stderr));
    }
    return 0;
}

// Helper to check if fd is one of our session's terminal file descriptors
static int ios_is_terminal_fd(int fd) {
    if (currentSession == NULL) return 0;
    if (fd == STDIN_FILENO || fd == STDOUT_FILENO || fd == STDERR_FILENO) return 1;
    if (thread_stdin != NULL && fd == fileno(thread_stdin)) return 1;
    if (thread_stdout != NULL && fd == fileno(thread_stdout)) return 1;
    if (thread_stderr != NULL && fd == fileno(thread_stderr)) return 1;
    if (currentSession->stdin != NULL && fd == fileno(currentSession->stdin)) return 1;
    if (currentSession->stdout != NULL && fd == fileno(currentSession->stdout)) return 1;
    if (currentSession->stderr != NULL && fd == fileno(currentSession->stderr)) return 1;
    if (currentSession->tty != NULL && fd == fileno(currentSession->tty)) return 1;
    return 0;
}

// Intercept ioctl to handle TIOCGWINSZ for terminal size queries
// This allows programs like joe, vim, less to get correct window size
// even when running through pipes instead of real PTYs
int ios_ioctl(int fd, unsigned long request, void* arg) {
    // Only intercept TIOCGWINSZ on terminal-related file descriptors
    if (request == TIOCGWINSZ && currentSession != NULL && ios_is_terminal_fd(fd)) {
        struct winsize* ws = (struct winsize*)arg;
        if (ws != NULL) {
            // Fill in window size from session's stored values
            ws->ws_col = (unsigned short)atoi(currentSession->columns);
            ws->ws_row = (unsigned short)atoi(currentSession->lines);
            ws->ws_xpixel = 0;
            ws->ws_ypixel = 0;
            return 0;  // Success
        }
    }
    // For all other cases, call the real ioctl
    return ioctl(fd, request, arg);
}

void ios_setStreams(FILE* _stdin, FILE* _stdout, FILE* _stderr) {
    if (currentSession == NULL) return;
    currentSession->stdin = _stdin;
    currentSession->stdout = _stdout;
    currentSession->stderr = _stderr;
    // Also set thread-local streams so ios_system() can read them when setting up params
    thread_stdin = _stdin;
    thread_stdout = _stdout;
    thread_stderr = _stderr;
}

void ios_setChildStreams(FILE* _stdin, FILE* _stdout, FILE* _stderr) {
    // Set child streams directly - used by pipeline stages to redirect I/O
    // These are used by ios_system() to set up params->stdin/stdout/stderr
    child_stdin = _stdin;
    child_stdout = _stdout;
    child_stderr = _stderr;
}

void ios_settty(FILE* _tty) {
    if (currentSession == NULL) return;
    currentSession->tty = _tty;
}

int ios_gettty(void) {
    if (currentSession == NULL) return -1;
    if (currentSession->tty == NULL) return -1;
    return fileno(currentSession->tty);
}

int ios_getstdin(void) {
    if (currentSession == NULL) return -1;
    if (currentSession->stdin == NULL) return -1;
    return fileno(currentSession->stdin);
}

// Allows commands that are not usually tty-based to get the tty (for password input in ssh/scp/sftp):
int ios_opentty(void) {
    if (currentSession == nil) { return -1; }
    if (currentSession->tty == NULL) return -1;
    currentSession->activePager = true;
    return fileno(currentSession->tty);
}

void ios_closetty(void) {
    if (currentSession == nil) { return; }
    currentSession->activePager = false;
}

int ios_activePager(void) {
    // All commands that read from tty instead of stdin:
    if (currentSession == nil) { return 0; }
    char* currentSessionCommandName;
    if (currentSession->numCommand <= 0)
        currentSessionCommandName = currentSession->commandName[0];
    else
        currentSessionCommandName = currentSession->commandName[currentSession->numCommand - 1];
    if ((strcmp(currentSessionCommandName, "less") == 0) ||
        (strcmp(currentSessionCommandName, "more") == 0)) {
        return 1;
    }
    if (currentSession->activePager) { return 1; }
    return 0;
}

void ios_stopInteractive(void) {
    // Some commands, like sftp, start as "interactive" (they handle all input), then become non-interactive (they let the shell handle input)
    // This could be merged with opentty / closetty above, but stopInteractive involves one more trip to WKWebView->evaluateJS, so it's better not to call it too often.
    void (*function)(void) = NULL;
    function = dlsym(RTLD_MAIN_ONLY, "stopInteractive");
    if (function == NULL) {
        // more extensive search, but more expensive too.
        function = dlsym(RTLD_DEFAULT, "stopInteractive");
    }
    if (function != NULL) {
        function();
    } else {
        IOS_TRACE(@"Could not find function stopInteractive");
    }
}

int ios_storeInteractive(void) {
    // Some commands, like dash, can be started from inside interactive or non-interactive commands. They need to restore the status afterwards.
    int (*function)(void) = NULL;
    function = dlsym(RTLD_MAIN_ONLY, "storeInteractive");
    if (function == NULL) {
        // more extensive search, but more expensive too.
        function = dlsym(RTLD_DEFAULT, "storeInteractive");
    }
    if (function != NULL) {
        return function();
    } else {
        IOS_TRACE(@"Could not find function storeInteractive");
        return 0;
    }
}

void ios_startInteractive(void) {
    // With aliasing, we can have commands that are interactive and not detected by the command-line interpreter.
    void (*function)() = NULL;
    function = dlsym(RTLD_MAIN_ONLY, "startInteractive");
    if (function == NULL) {
        // more extensive search, but more expensive too.
        function = dlsym(RTLD_DEFAULT, "startInteractive");
    }
    if (function != NULL) {
        function();
    } else {
        IOS_TRACE(@"Could not find function startInteractive.");
    }
}

static int isInteractive(const char* command) {
    // let interactiveRegexp = /^vim|^ipython|^less|^more|^ssh|^scp|^sftp|^jump|\|&? *less|\|&? *more|^man|^pico/;
    if (strncmp(command, "vim", 3) == 0) return true;
    if (strncmp(command, "pico", 4) == 0) return true;
    if (strncmp(command, "ipython", 7) == 0) return true;
    if (strncmp(command, "isympy", 6) == 0) return true;
    if (strncmp(command, "less", 4) == 0) return true;
    if (strncmp(command, "more", 4) == 0) return true;
    if (strncmp(command, "ssh", 3) == 0) return true;
    if (strncmp(command, "scp", 3) == 0) return true;
    if (strncmp(command, "man", 3) == 0) return true;
    if (strncmp(command, "sftp", 4) == 0) return true;
    if (strncmp(command, "jump", 4) == 0) return true;
    return false;
}

void ios_setContext(const void *context) {
    if (currentSession == NULL) return;
    // IOS_TRACE(@"Setting session context to: %s\n", (char*)context);
    currentSession->context = context;
}

const void* ios_getContext(void) {
    if (currentSession == NULL) return NULL;
    // IOS_TRACE(@"getting session context, %x currentSession->context: %s\n", currentSession, (char*)currentSession->context);
    if (currentSession->context != sh_session)
        return currentSession->context;
    else
        return parentSession->context;
}

bool ios_sessionCancelRequested(void) {
    if (currentSession == NULL) return false;
    ios_cancel_scope_t *scope = ios_current_cancel ?: &currentSession->cancel;
    return atomic_load(&scope->requested);
}

void ios_sessionClearCancel(void) {
    if (currentSession == NULL) return;
    ios_session_clear_cancel(currentSession);
}

int ios_sessionCancelFD(void) {
    if (currentSession == NULL) return -1;
    return ios_session_cancel_fd(currentSession);
}

// For customization:
// replaces a function  (e.g. ls_main) with another one, provided by the user (ls_mine_main)
// if the function does not exist, add it to the list
// if "allOccurences" is true, search for all commands that share the same function, replace them too.
// ("compress" and "uncompress" both point to compress_main. You probably want to replace both, but maybe
// you just happen to have a very fast uncompress, different from compress).
// We work with function names, not function pointers.
void replaceCommand(NSString* commandName, NSString* functionName, bool allOccurences) {
    // Does that function exist / is reachable? We've had problems with stripping.
    int (*function)(int ac, char** av) = NULL;
    function = dlsym(RTLD_MAIN_ONLY, functionName.UTF8String);
    if (function == NULL) {
        // more extensive search, but more expensive too.
        function = dlsym(RTLD_DEFAULT, functionName.UTF8String);
    }
    if (!function) {
        IOS_TRACE(@"replaceCommand: %@ (%s) does not exist", functionName, functionName.UTF8String);
        return; // if not, we don't replace.
    }
    if (commandList == nil) initializeCommandList();
    NSArray* oldValues = [commandList objectForKey: commandName];
    NSString* oldFunctionName = nil;
    if (oldValues != nil) oldFunctionName = oldValues[1];
    NSMutableDictionary *mutableDict = [commandList mutableCopy];
    mutableDict[commandName] = [NSArray arrayWithObjects: @"MAIN", functionName, @"", @"file", nil];
    
    if ((oldFunctionName != nil) && allOccurences) {
        // scan through all dictionary entries
        for (NSString* existingCommand in mutableDict.allKeys) {
            NSArray* currentPosition = [mutableDict objectForKey: existingCommand];
            if ([currentPosition[1] isEqualToString:oldFunctionName])
                [mutableDict setValue: [NSArray arrayWithObjects: @"MAIN", functionName, @"", @"file", nil] forKey: existingCommand];
        }
    }
    commandList = [mutableDict copy]; // back to non-mutable version
}

// Register a command with a direct function pointer, bypassing dlsym.
// Use this for commands defined with @_cdecl in Swift, where Whole Module
// Optimization + archive stripping removes symbols that dlsym needs.
// The function pointer is stored directly and used at execution time —
// no symbol table lookup required.
void registerCommandFunction(NSString* commandName, int (*function)(int, char**)) {
    if (commandName == nil || function == NULL) return;
    if (registeredCommandFunctions == nil) {
        registeredCommandFunctions = [[NSMutableDictionary alloc] initWithCapacity:16];
    }
    registeredCommandFunctions[commandName] = [NSValue valueWithPointer:function];
}

// For customization:
// Add an entire plist file defining multiple commands. Commands follow the same syntax as initializeCommandList:
//
// key = command name, followed by an array of 4 components:
// 1st component: name of digital library (can be "MAIN" if command is defined inside program)
// 2nd component: name of function to be called
// 3rd component: chain sent to getopt (for arguments in autocomplete)
// 4th component: takes a file/directory as argument
//
// Example:
//    <key>rlogin</key>
// <array>
// <string>libnetwork_ios.dylib</string>
// <string>rlogin_main</string>
// <string>468EKLNS:X:acde:fFk:l:n:rs:uxy</string>
// <string>no</string>
// </array>
NSError* addCommandList(NSString* fileLocation) {
    if (commandList == nil) initializeCommandList();
    NSError* error;
    
    NSURL *locationURL = [NSURL fileURLWithPath:fileLocation isDirectory:NO];
    if ([locationURL checkResourceIsReachableAndReturnError:&error] == NO) {
        fprintf(stderr, "Resource dictionary %s not found", fileLocation.UTF8String);
        return error;
    }

    NSData* dataLoadedFromFile = [NSData dataWithContentsOfFile:fileLocation  options:0 error:&error];
    if (!dataLoadedFromFile) return error;
    NSDictionary* newCommandList = [NSPropertyListSerialization propertyListWithData:dataLoadedFromFile options:NSPropertyListImmutable format:NULL error:&error];
    if (!newCommandList) return error;
    // merge the two dictionaries:
    NSMutableDictionary *mutableDict = [commandList mutableCopy];
    [mutableDict addEntriesFromDictionary:newCommandList];
    commandList = [mutableDict copy];
    return NULL;
}


NSString* commandsAsString(void) {
    
    if (commandList == nil) initializeCommandList();
    
    NSError * err;
    NSData * jsonData = [NSJSONSerialization  dataWithJSONObject:commandList.allKeys options:0 error:&err];
    NSString * myString = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
    
    return myString;
}

NSArray* commandsAsArray(void) {
    if (commandList == nil) initializeCommandList();
    return commandList.allKeys;
}

static char *getLastCharacterOfArgument(const char *argument) {
    return ios_shell_find(argument, " ");
}

static bool isBackgroundCommand(char* command) {
    if (backgroundCommandList == nil) {
        return false;
    }
    if (command == NULL) {
        return false;
    }
    NSString *commandAsString = [NSString stringWithUTF8String: command];
    for (NSString* commandInList in backgroundCommandList) {
        if ([commandInList isEqualToString: commandAsString]) {
            // IOS_TRACE(@"%s is a backgroundCommand\n", command);
            return true;
        }
        if ([commandInList hasSuffix:@"*"]) {
            NSString* shortCommand = commandInList;
            shortCommand = [shortCommand substringToIndex:[shortCommand length] - 1];
            while ([shortCommand hasSuffix:@" "]) {
                shortCommand = [shortCommand substringToIndex:[shortCommand length] - 1];
            }
            if ([commandAsString hasPrefix: shortCommand]) {
                // IOS_TRACE(@"%s is a backgroundCommand\n", command);
                return true;
            }
        }
    }
    return false;
}

int ios_system(const char *inputCmd) {
    return ios_run_command(inputCmd, NULL);
}

static bool borrowedStream(FILE *stream) {
    return !stream || stream == thread_stdin || stream == thread_stdout || stream == thread_stderr ||
        stream == stdin || stream == stdout || stream == stderr;
}

static void replaceStream(functionParameters *p, FILE **slot, FILE *stream) {
    FILE *old = *slot;
    *slot = stream;
    if (!borrowedStream(old) && old != p->stdin && old != p->stdout && old != p->stderr)
        fclose(old);
}

static void discardCommand(functionParameters *p) {
    replaceStream(p, &p->stdin, NULL);
    replaceStream(p, &p->stdout, NULL);
    replaceStream(p, &p->stderr, NULL);
    ios_env_release(p->environment);
    ios_cancel_release(p->cancel);
    for (int i = 0; i < p->argc; ++i) free(p->argv[i]);
    free(p->argv);
    free(p);
}

static int ios_dispatch_command(const char *inputCmd, char *const literalArgv[], bool *locked);

static int ios_run_command(const char *inputCmd, char *const literalArgv[]) {
    if (!currentSession) ios_switchSession(default_session_id);
    int error = currentSession ? acquireCwd() : ENOENT;
    if (error) {
        ios_storeThreadId(0);
        if (error == ECANCELED) return 130;
        fprintf(thread_stderr ?: stderr, "Cannot enter working directory: %s\n", strerror(error));
        return 1;
    }

    int result;
    pthread_cleanup_push(releaseCwd, NULL);
    bool locked = false;
    ios_env_t *saved = ios_env_local();
    @try {
        if (inputCmd && ![NSString stringWithUTF8String:inputCmd]) {
            ios_storeThreadId(0);
            result = 1;
        } else {
            result = ios_dispatch_command(inputCmd, literalArgv, &locked);
        }
    } @catch (NSException *exception) {
        ios_storeThreadId(0);
        fprintf(thread_stderr ?: stderr, "ios_system: invalid command\n");
        result = 1;
    } @finally {
        if (locked) pthread_mutex_unlock(&ios_system_mutex);
        ios_env_use(saved);
    }
    pthread_cleanup_pop(1);
    return result;
}

static int ios_dispatch_command(const char *inputCmd, char *const literalArgv[], bool *locked) {
    // Nested commands belong to the same cancellation scope as their caller.
    if (is_command_thread || ios_current_cancel) {
        if (ios_sessionCancelRequested()) {
            ios_storeThreadId(0);
            return 130;
        }
    } else {
        ios_session_clear_cancel(currentSession);
        int status = ios_async_begin_dispatch(currentSession);
        if (status) {
            ios_storeThreadId(0);
            return status;
        }
    }

    IOS_TRACE(@"command = %s pid= %d\n", inputCmd, ios_currentPid());

    // Lock mutex to protect global state
    // during parallel pipeline execution
    pthread_mutex_lock(&ios_system_mutex);
    *locked = true;

    char* command;
    // The names of the files for stdin, stdout, stderr
    char* inputFileName = 0;
    char* outputFileName = 0;
    char* errorFileName = 0;
    // Where the symbols "<", ">" or "2>" were.
    // to be replaced by 0x0 later.
    char* outputFileMarker = 0;
    char* inputFileMarker = 0;
    char* errorFileMarker = 0;
    bool  sharedErrorOutput = false;
    currentSession->global_errno = 0;
    IOS_TRACE(@"Starting command: %s currentSession->isMainThread: %d", inputCmd, currentSession->isMainThread);
    // Don't start if the command is NULL:
    if (inputCmd == NULL) {
        ios_storeThreadId(0);
        pthread_mutex_unlock(&ios_system_mutex);
        *locked = false;
        return 0;
    }

    // initialize:
    if (thread_stdin == 0) thread_stdin = currentSession->stdin;
    if (thread_stdout == 0) thread_stdout = currentSession->stdout;
    if (thread_stderr == 0) thread_stderr = currentSession->stderr;
    if (thread_context == 0) thread_context = currentSession->context;

    char* cmd = strdup(inputCmd);
    char* maxPointer = cmd + strlen(cmd);
    char* originalCommand = cmd;
    command = cmd;
    if (literalArgv) goto configureStreams;
    if (cmd[0] == '(') {
        // Standard vim encoding: command between parentheses
        command = cmd + 1;
        char* endCmd = strstrquoted(command, ")"); // remove closing parenthesis
        if (endCmd) {
            endCmd[0] = ' ';
            assert(endCmd < maxPointer);
            // inputFileMarker = endCmd + 1;
        }
    } else command = cmd;
    // fprintf(thread_stderr, "Command sent: %s \n", command);
    // Is the command an environment variable?
    if (command[0] == '$') {
        const char* newName = ios_getenv(command + 1);
        if (newName != NULL) {
            free(originalCommand);
            originalCommand = strdup(newName);
            cmd = originalCommand;
            maxPointer = cmd + strlen(cmd);
            command = originalCommand;
        }
    }

    // PHASE 2.5: Command substitution expansion ($(...) and `...`)
    // Unlock mutex before calling - substitution may recursively call ios_system()
    pthread_mutex_unlock(&ios_system_mutex);
    *locked = false;
    char* expandedCmd = ios_expand_substitutions(command);
    pthread_mutex_lock(&ios_system_mutex);
    *locked = true;
    if (expandedCmd != NULL && expandedCmd != command) {
        free(originalCommand);
        originalCommand = cmd = command = expandedCmd;
        maxPointer = cmd + strlen(cmd);
    }

    // PHASE 2.6: Semicolon handling (sequential execution)
    // Check for ; operator outside of quotes
    char* semicolonPos = strstrquoted((char*)command, ";");
    if (semicolonPos != NULL) {
        IOS_TRACE(@"[ios_system] Detected semicolon, using sequential execution: %s", command);
        // Unlock mutex - sequential execution will recursively call ios_system().
        // ios_execute_sequential() releases any outer ios_fork() sentinel at
        // its entry to avoid pid_mtx deadlock when nested under a wrapper.
        pthread_mutex_unlock(&ios_system_mutex);
        *locked = false;
        int returnValue = ios_execute_sequential(command);
        free(originalCommand);
        return returnValue;
    }

    // PHASE 2.7: Conditional operators (&& and ||)
    // Check for && or || operators outside of quotes
    char* andPos = strstrquoted((char*)command, "&&");
    char* orPos = strstrquoted((char*)command, "||");
    if (andPos != NULL || orPos != NULL) {
        // Make sure it's not part of a pipe operator (|& or &|)
        bool is_conditional = true;
        if (orPos != NULL) {
            // Check if this is actually a pipe with shared stderr
            char* pipeCheck = strstrquoted((char*)command, "|");
            if (pipeCheck != NULL && (pipeCheck == orPos || pipeCheck + 1 == orPos)) {
                is_conditional = false;  // This is |& or part of pipeline
            }
        }
        if (is_conditional) {
            IOS_TRACE(@"[ios_system] Detected conditional operators, using conditional execution: %s", command);
            // Unlock mutex - conditional execution will recursively call ios_system().
            // ios_execute_conditional() releases any outer ios_fork() sentinel at
            // its entry to avoid pid_mtx deadlock when nested under a wrapper.
            pthread_mutex_unlock(&ios_system_mutex);
            *locked = false;
            int returnValue = ios_execute_conditional(command);
            free(originalCommand);
            return returnValue;
        }
    }

    // Split compound commands first. Each pipeline stage or list element
    // gets its own prefix scope, including when called recursively by env.
    if (!strstrquoted(command, "|")) {
        bool scoped = false;
        while (*command) {
            char *end = strstrquoted(command, " ");
            char *eq = strchr(command, '=');
            if (!end || !eq || eq >= end || eq == command ||
                (*command >= '0' && *command <= '9') ||
                command + strspn(command, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_") != eq)
                break;
            *end = *eq = 0;
            ios_env_t *env = scoped ? NULL : ios_env_snapshot();
            if ((!scoped && (!env || ios_env_use(env) < 0)) ||
                ios_setenv(command, unquoteArgument(eq + 1), 1) < 0) {
                free(originalCommand);
                ios_storeThreadId(0);
                return 1;
            }
            scoped = true;
            command = end + 1;
            while (*command == ' ') command++;
        }
    }

    // alias expansion *before* input, output and error redirection.
    if ((command[0] != '\\') && (sessionAliases() != nil)) {
        // \command = cancel aliasing, get the original command
        char* commandForParsing = strdup(command);
        char* firstSpace = strstrquoted(commandForParsing, " ");
        if (firstSpace != NULL) { *firstSpace = 0; }
        NSString* commandAsString = [NSString stringWithCString:commandForParsing encoding:NSUTF8StringEncoding];
        NSArray<NSString*>* aliasedCommand = lookupAlias(commandAsString);
        if (aliasedCommand != nil) {
            IOS_TRACE(@"%s %s %s", aliasedCommand[0].UTF8String, aliasedCommand[1].UTF8String, aliasedCommand[2].UTF8String);
            // NSString.length counts UTF-16 units, not the bytes in argv.
            NSMutableArray *parts = [NSMutableArray arrayWithObject:aliasedCommand[0]];
            char *args = firstSpace ? firstSpace + 1 : NULL;
            char *rest = args && [aliasedCommand[2] isEqualToString:@"afterFirst"]
                ? strstrquoted(args, " ") : NULL;
            if (rest) *rest++ = 0;
            if (args) [parts addObject:@(args)];
            if (aliasedCommand[2].length) [parts addObject:aliasedCommand[1]];
            if (rest) [parts addObject:@(rest)];
            char *newCommand = strdup([parts componentsJoinedByString:@" "].UTF8String);
            if (newCommand != NULL) {
                free(originalCommand);
                // After alias expansion, the new command replaces the old one:
                originalCommand = newCommand;
                cmd = newCommand;
                maxPointer = cmd + strlen(cmd);
                command = newCommand;
            }
        }
        free(commandForParsing);
    }
    // Maybe we aliased to an interactive command (vim, ssh, less, more, man, scp, sftp)
    // We need to tell the command line editor:
    if (isInteractive(command)) {
        ios_startInteractive();
    }
    // IOS_TRACE(@"command after alias expansion= %s\n", command);

    // PHASE 3.2: Check for pipeline and use parallel pipeline scheduler
    // Simple check: does command contain '|' that's not part of ||, |&, or &|?
    char* simplePipeCheck = strstrquoted(command, "|");
    if (simplePipeCheck) {
        // This is a pipeline - use parallel execution
        IOS_TRACE(@"[ios_system] Detected pipeline, using parallel scheduler: %s", command);

        ios_pipeline_options_t pipeline_opts = {
            .share_stderr = false,  // Will be detected by parser
            .input = thread_stdin,
            .output = thread_stdout,
            .error = thread_stderr,
            .session = (currentSession ? (void*)currentSession->context : NULL)
        };

        // Unlock mutex before pipeline execution - pipeline stages will call ios_system()
        // and need to acquire the mutex themselves
        pthread_mutex_unlock(&ios_system_mutex);
        *locked = false;

        // ios_pipeline_execute() releases any outer ios_fork() sentinel at
        // its entry to avoid pid_mtx deadlock when nested under a wrapper.
        ios_pipeline_t* pipeline = ios_pipeline_execute(command, &pipeline_opts);
        if (!pipeline) {
            IOS_TRACE(@"[ios_system] Pipeline creation failed");
            free(originalCommand);
            return -1;
        }

        int result = ios_pipeline_wait(pipeline, -1);
        ios_pipeline_destroy(pipeline);

        free(originalCommand);
        return result;
    }
configureStreams:
    // Search for input, output and error redirection
    // They can be in any order, although the usual are:
    // command < input > output 2> error, command < input > output 2>&1 or command < input >& output
    // The last two are equivalent. Vim prefers the second.
    // Search for input file "< " and output file " >"
    if (!inputFileMarker) inputFileMarker = command;
    outputFileMarker = inputFileMarker;
    functionParameters *params = calloc(1, sizeof(*params));
    if (params == NULL) {
        free(originalCommand);
        IOS_TRACE(@"Unable to allocate params in ios_system");
        ios_storeThreadId(0);
        pthread_mutex_unlock(&ios_system_mutex);
        *locked = false;
        return -1;
    }
    // If child_streams have been defined (in dup2 or popen), the new thread takes them.
    params->stdin = child_stdin;
    params->stdout = child_stdout;
    params->stderr = child_stderr;
    params->session = currentSession;
    params->backgroundCommand = isBackgroundCommand(command);
    params->numInterpreter = 0;

    params->context = thread_context;
  
    child_stdin = child_stdout = child_stderr = NULL;
    params->argc = 0; params->argv = 0; params->argv_ref = 0;
    params->function = NULL; params->isPipeOut = false; params->isPipeErr = false;
    if (!literalArgv) {
        // scan until first "<" (input file)
        inputFileMarker = strstrquoted(inputFileMarker, "<");
        // scan until first non-space character:
        if (inputFileMarker) {
            if ((strlen(inputFileMarker) > 1) && (inputFileMarker[1] == '=')) {
                // >= (used by pip install, e.g. "setuptools<=56"
                // This is very specific. pip needs it, other commands act differently.
                char* doubleDashMarker = strstrquoted(command, " -- ");
                // Is there a double dash before the ">="? If not keep going.
                if (!doubleDashMarker || (doubleDashMarker > inputFileMarker)) {
                    inputFileName = inputFileMarker + 1; // skip past '<'
                }
            } else {
                inputFileName = inputFileMarker + 1; // skip past '<'
            }
            if (inputFileName) {
                // skip past all spaces
                while ((inputFileName[0] == ' ') && strlen(inputFileName) > 0) inputFileName++;
            }
        }
        // is there a pipe ("|", "&|" or "|&")
        // We assume here a logical command order: < before pipe, pipe before >.
        // TODO: check what happens for unlogical commands. Refuse them, but gently.
        // TODO: implement tee, because that has been removed
        char* pipeMarker = strstrquoted(outputFileMarker,"&|");
        if (!pipeMarker) pipeMarker = strstrquoted(outputFileMarker,"|&"); // both seem to work
        if (pipeMarker) {
            bool pushMainThread = currentSession->isMainThread;
            currentSession->isMainThread = false;
            if (params->stdout != 0) thread_stdout = params->stdout;
            if (params->stderr != 0) thread_stderr = params->stderr;
            // if popen fails, don't start the command
            params->stdout = ios_popen(pipeMarker+2, "w");
            params->stderr = params->stdout;
            currentSession->isMainThread = pushMainThread;
            pipeMarker[0] = 0x0;
            sharedErrorOutput = true;
            if (params->stdout == NULL) { // pipe open failed, return before we start a command
                IOS_TRACE(@"Failed launching pipe for %s\n", pipeMarker+2);
                ios_storeThreadId(0);
                discardCommand(params);
                free(originalCommand); // releases cmd, which was a strdup of inputCommand
                pthread_mutex_unlock(&ios_system_mutex);
                *locked = false;
                return currentSession->global_errno;
            }
        } else {
            pipeMarker = strstrquoted(outputFileMarker,"|");
            if (pipeMarker) {
                bool pushMainThread = currentSession->isMainThread;
                currentSession->isMainThread = false;
                if (params->stdout != 0) thread_stdout = params->stdout;
                if (params->stderr != 0) thread_stderr = params->stderr; // ?????
                // if popen fails, don't start the command
                params->stdout = ios_popen(pipeMarker+1, "w");
                currentSession->isMainThread = pushMainThread;
                pipeMarker[0] = 0x0;
                if (params->stdout == NULL) { // pipe open failed, return before we start a command
                    IOS_TRACE(@"Failed launching pipe for %s\n", pipeMarker+1);
                    ios_storeThreadId(0);
                    discardCommand(params);
                    free(originalCommand); // releases cmd, which was a strdup of inputCommand
                    pthread_mutex_unlock(&ios_system_mutex);
                    *locked = false;
                    return currentSession->global_errno;
                }
            }
        }
        // We have removed the pipe part. Still need to parse the rest of the command
        // Must scan in strstr by reverse order of inclusion. So "2>&1" before "2>" before ">"
        errorFileMarker = strstrquoted(outputFileMarker,"&>"); // both stderr/stdout sent to same file
        // output file name will be after "&>"
        if (errorFileMarker) { outputFileName = errorFileMarker + 2; outputFileMarker = errorFileMarker; }
        if (!errorFileMarker) {
            // TODO: 2>&1 before > means redirect stderr to (current) stdout, then redirects stdout
            // ...except with a pipe.
            // Currently, we don't check for that.
            errorFileMarker = strstrquoted(outputFileMarker,"2>&1"); // both stderr/stdout sent to same file
            if (errorFileMarker) {
                outputFileName = NULL;
                if (params->stdout) params->stderr = params->stdout;
                outputFileMarker = strstrquoted(outputFileMarker, ">");
                if (outputFileMarker - errorFileMarker == 1) // the first '>' was the one from '2>&1'
                    outputFileMarker = strstrquoted(outputFileMarker + 2, ">"); // is there one after that?
                if (outputFileMarker)
                    outputFileName = outputFileMarker + 1; // skip past '>'
            }
        }
        if (errorFileMarker) { sharedErrorOutput = true; }
        else {
            // specific name for error file?
            errorFileMarker = strstrquoted(outputFileMarker,"2>");
            if (errorFileMarker) {
                errorFileName = errorFileMarker + 2; // skip past "2>"
                // skip past all spaces:
                while ((errorFileName[0] == ' ') && strlen(errorFileName) > 0) errorFileName++;
            }
        }
        // scan until first ">"
        bool appendToFileName = false;
        if (!sharedErrorOutput) {
            // output and append.
            outputFileMarker = strstrquoted(outputFileMarker, ">");
            if (outputFileMarker) {
                if ((strlen(outputFileMarker) > 1) && (outputFileMarker[1] == '>')) { // >>
                    outputFileName = outputFileMarker + 2; // skip past ">>"
                    appendToFileName = true;
                } else if ((strlen(outputFileMarker) > 1) && (outputFileMarker[1] == '=')) {
                    // >= (used by pip install, e.g. "setuptools>=56,!=61.0.0"
                    // This is very specific. pip needs it, other commands act differently.
                    char* doubleDashMarker = strstrquoted(command, " -- ");
                    // Is there a double dash before the ">="? If not keep going.
                    if (!doubleDashMarker || (doubleDashMarker > outputFileMarker)) {
                        outputFileName = outputFileMarker + 1; // skip past '>'
                    } // Otherwise do nothing
                } else {
                    outputFileName = outputFileMarker + 1; // skip past '>'
                }
            }
        } else {
            if (outputFileName == NULL)
                outputFileMarker = NULL;
        }
        if (outputFileName) {
            while ((outputFileName[0] == ' ') && strlen(outputFileName) > 0) outputFileName++;
        }
        if (errorFileName && (outputFileName == errorFileName)) {
            // we got the same ">" twice, pick the next one ("2>" was before ">")
            outputFileMarker = errorFileName;
            outputFileMarker = strstrquoted(outputFileMarker, ">");
            if (outputFileMarker) {
                if ((strlen(outputFileMarker) > 1) && (outputFileMarker[1] == '>')) { // >>
                    outputFileName = outputFileMarker + 2; // skip past ">>"
                    appendToFileName = true;
                } else {
                    outputFileName = outputFileMarker + 1; // skip past '>'
                }
                while ((outputFileName[0] == ' ') && strlen(outputFileName) > 0) outputFileName++;
            } else outputFileName = NULL; // Only "2>", but no ">". It happens.
        }
        if (outputFileName) {
            char* endFile = getLastCharacterOfArgument(outputFileName);
            if (endFile) endFile[0] = 0x00; // end output file name at first space
            assert(endFile <= maxPointer);
        }
        if (inputFileName) {
            char* endFile = getLastCharacterOfArgument(inputFileName);
            if (endFile) endFile[0] = 0x00; // end input file name at first space
            assert(endFile <= maxPointer);
        }
        if (errorFileName) {
            char* endFile = getLastCharacterOfArgument(errorFileName);
            if (endFile) endFile[0] = 0x00; // end error file name at first space
            assert(endFile <= maxPointer);
        }
        // insert chain termination elements at the beginning of each filename.
        // Must be done after the parsing.
        if (inputFileMarker) inputFileMarker[0] = 0x0;
        // There was a test " && (params->stdout == NULL)" below. Why?
        if (outputFileMarker) outputFileMarker[0] = 0x0; // There
        if (errorFileMarker) errorFileMarker[0] = 0x0;
        const char *files[] = { inputFileName, outputFileName, errorFileName };
        const char *modes[] = { "r", appendToFileName ? "a" : "w", "w" };
        FILE **streams[] = { &params->stdin, &params->stdout, &params->stderr };
        for (int i = 0; i < 3; i++) {
            if (i == 2 && sharedErrorOutput) {
                replaceStream(params, &params->stderr, params->stdout ?: thread_stdout);
            } else if (files[i]) {
                const char *path = ios_expandFilename((char *)files[i]);
                FILE *file = ios_command_fopen(path, modes[i]);
                if (!file) {
                    fprintf(thread_stderr, "%s: %s\n", files[i], strerror(errno));
                    discardCommand(params);
                    free(originalCommand);
                    ios_storeThreadId(0);
                    return 1;
                }
                replaceStream(params, streams[i], file);
            }
        }
    }
    if (params->stdin == NULL) params->stdin = thread_stdin;
    if (params->stdout == NULL) params->stdout = thread_stdout;
    if (params->stderr == NULL) params->stderr = thread_stderr;
    IOS_TRACE(@"After files parsing, stdout %x stderr %x \n", params->stdout,  params->stderr);
    int argc = 0;
    size_t capacity = 2; // first word and NULL sentinel
    if (literalArgv) {
        while (literalArgv[argc]) argc++;
        capacity = argc + 1;
    } else {
        for (char *p = command; *p; p++) if (*p == ' ') capacity++;
    }
    char **argv = malloc(capacity * sizeof(*argv));
    bool *dontExpand = calloc(capacity, sizeof(*dontExpand));
    if (literalArgv) {
        memcpy(argv, literalArgv, argc * sizeof(*argv));
        memset(dontExpand, true, argc * sizeof(*dontExpand));
    }
    char *str = command;
    while (!literalArgv && *str) {
        argv[argc] = str;
        dontExpand[argc] = false;
        argc += 1;
        if ((argc == 2) && (strcmp(argv[0], "alias") == 0)) {
            // avoid issues with the syntax alias thing="other ~stuff", where ~stuff gets expanded.
            // We do that by changing it into alias thing "other ~stuff"
            char* equalSignPosition = strstrquoted(str, "=");
            char* spacePosition = strstrquoted(str, " ");
            if ((spacePosition != NULL) && (equalSignPosition != NULL)) {
                // There is both a space and an equal sign
                if (spacePosition > equalSignPosition) {
                    // the space happens after the equal sign
                    *equalSignPosition = ' ';
                }
            }
        }
        char* end = getLastCharacterOfArgument(str);
        bool mustBreak = end == NULL;
        if (!mustBreak) end[0] = 0x0;
        // Quoted segments may follow an unquoted prefix (e.g. name='value').
        dontExpand[argc-1] = strpbrk(str, "'\"\\") != NULL;
        argv[argc-1] = unquoteArgument(argv[argc-1]);
        if (mustBreak) break;
        str = end + 1;
        assert((size_t)argc < capacity);
        while (str && (str[0] == ' ')) str++; // skip multiple spaces
    }
    argv[argc] = NULL;
    if (argc != 0) {
        // These arguments point into originalCommand or the caller's argv.
        // We need to change them (environment variables expansion, ~ expansion, etc)
        // Duplicate everything so we can realloc:
        char** argv_copy = (char **)malloc(sizeof(char*) * (argc + 1));
        for (int i = 0; i < argc; i++) argv_copy[i] = strdup(argv[i]);
        argv_copy[argc] = NULL;
        free(argv);
        argv = argv_copy;
        // We have the arguments. Parse them for environment variables, ~, etc.
        for (int i = 1; i < argc; i++) if (!dontExpand[i]) {  argv[i] = parseArgument(argv[i], argv[0]); }
        // wildcard expansion (*, ?, []...) Has to be after $ and ~ expansion, results in larger arguments
        for (int i = 1; i < argc; i++) if (!dontExpand[i]) {
            if (strstrquoted (argv[i],"*") || strstrquoted (argv[i],"?") || strstrquoted (argv[i],"[")) {
                glob_t gt;
                if (glob(argv[i], 0, NULL, &gt) == 0) {
                    free(argv[i]);
                    argc += gt.gl_matchc - 1;
                    argv = (char **)realloc(argv, sizeof(char*) * (argc + 1));
                    dontExpand = (bool *)realloc(dontExpand, sizeof(bool) * (argc + 1));
                    // Move everything after i by gt.gl_matchc - 1 steps up:
                    for (int j = argc; j - gt.gl_matchc + 1 > i; j--) {
                        argv[j] = argv[j - gt.gl_matchc + 1];
                        dontExpand[j] = dontExpand[j - gt.gl_matchc + 1];
                    }   
                    for (int j = 0; j < gt.gl_matchc; j++) {
                        argv[i + j] = strdup(gt.gl_pathv[j]);
                    }
                    i += gt.gl_matchc - 1;
                    globfree(&gt);
                } else {
                    // If there is no match, leave parameter as is, continue with command.
                    // Not exactly Unix behaviour, but more convenient on Phones.
                    // fprintf(params->stderr, "%s: %s: No match\n", argv[0], argv[i]);
                    // fflush(params->stderr);
                    globfree(&gt);
                }
            }
        }
        free(dontExpand);
        if (!literalArgv && argv[0][0] == '\\') {
            size_t len_with_terminator = strlen(argv[0] + 1) + 1;
            memmove(argv[0], argv[0] + 1, len_with_terminator);
        } else  {
            NSString* commandName = [NSString stringWithCString:argv[0]  encoding:NSUTF8StringEncoding];
            // strcpy(currentSession->commandName, argv[0]);
            ios_session_write_lock(currentSession);
            if ((currentSession->numCommand <= 0) && (strlen(currentSession->commandName[0]) == 0)) {
                strlcpy(currentSession->commandName[0], argv[0], NAME_MAX);
                currentSession->numCommand = 1;
            } else {
                if (currentSession->numCommand >= currentSession->numCommandsAllocated) {
                    int oldCommandsAllocated = currentSession->numCommandsAllocated;
                    currentSession->numCommandsAllocated += 10;
                    currentSession->commandName = realloc(currentSession->commandName, sizeof(char*) * currentSession->numCommandsAllocated);
                    for (int i = oldCommandsAllocated; i < currentSession->numCommandsAllocated; i++) {
                        currentSession->commandName[i] = malloc(sizeof(char) * NAME_MAX);
                    }
                }
                strlcpy(currentSession->commandName[currentSession->numCommand], argv[0], NAME_MAX);
                currentSession->numCommand += 1;
            }
            ios_session_write_unlock(currentSession);
            if ([commandName hasPrefix:@"~/"]) {
                const char *home = ios_getenv("HOME");
                if (home) commandName = [@(home) stringByAppendingPathComponent:[commandName substringFromIndex:2]];
            }
            if (commandList == nil) initializeCommandList();
            NSString *path = [NSString stringWithUTF8String:ios_getenv("PATH") ?: ""] ?: @"";
            NSArray<NSString *> *prefix = ios_resolve_command(commandName, path, commandList);
            if (prefix.count) {
                // Replace argv[0], retaining every original argument and the NULL sentinel.
                int extra = (int)prefix.count - 1;
                argv = realloc(argv, (argc + extra + 1) * sizeof(*argv));
                free(argv[0]);
                memmove(argv + prefix.count, argv + 1, argc * sizeof(*argv));
                for (NSUInteger i = 0; i < prefix.count; i++) argv[i] = strdup(prefix[i].UTF8String);
                argc += extra;
            }
        }
        IOS_TRACE(@"After command parsing, stdout %x stderr %x \n", params->stdout,  params->stderr);
        // This line causes an error, and the previous one is not executed. Recompile.
        // IOS_TRACE(@"After command parsing, stdout %d stderr %d \n", fileno(params->stdout),  fileno(params->stderr));
        // fprintf(thread_stderr, "Command after parsing: ");
        // for (int i = 0; i < argc; i++)
        //    fprintf(thread_stderr, "[%s] ", argv[i]);
        // We've reached this point: either the command is a file, from a script we support,
        // and we have inserted the name of the script at the beginning, or it is a builtin command
        int (*function)(int ac, char** av) = NULL;
        void* handle = NULL;
        if (commandList == nil) initializeCommandList();
        NSString* commandName = [NSString stringWithCString:argv[0] encoding:NSUTF8StringEncoding];
        if ([commandName isEqualToString:@"sh"]) {
            // Route all sh invocations to dash (real POSIX shell).
            // dash_ios handles -c, scripts, and interactive mode.
            commandName = @"dash";
            argv[0] = realloc(argv[0], 5);
            strcpy(argv[0], "dash");
        }
        //
        // Check command resolution cache first (for non-interpreter commands)
        NSDictionary* cachedCmd = commandResolutionCache[commandName];
        bool usedCache = false;
        if (cachedCmd != nil && [cachedCmd[@"type"] isEqualToString:@"builtin"]) {
            // Don't use cache for special multi-instance commands
            if (![commandName hasPrefix:@"python"] &&
                ![commandName hasPrefix:@"perl"] &&
                ![commandName hasPrefix:@"tex"] &&
                ![commandName hasPrefix:@"latex"] &&
                ![commandName hasPrefix:@"ssh"] &&
                ![commandName isEqualToString:@"curl"]) {
                void* cachedHandle = [cachedCmd[@"handle"] pointerValue];
                void* cachedFunc = [cachedCmd[@"funcPtr"] pointerValue];
                if (cachedFunc != NULL) {
                    function = cachedFunc;
                    handle = cachedHandle;
                    usedCache = true;
                    IOS_TRACE(@"Cache hit for command: %s", commandName.UTF8String);
                }
            }
        }

        NSArray* commandStructure = [commandList objectForKey: commandName];
        if (!usedCache && commandStructure != nil) {
            NSString* libraryName = commandStructure[0];
            NSString* functionName = commandStructure[1];
            // Python, Perl and TeX can have multiple commands calling themselves:
            // hasPrefix covers python, python3, python3.9.
            if ([commandName hasPrefix: @"python"]) {
                // Ability to start multiple python3 scripts (required for Jupyter notebooks):
                // Use thread-safe interpreter pool with 1-second timeout
                ios_interp_pool_init();

                // Try to acquire a Python interpreter slot (1000ms timeout)
                ios_interp_slot_handle_t* handle = ios_interp_acquire(IOS_INTERP_PYTHON, 1000);

                if (handle == NULL) {
                    // Timeout - all slots busy
                    if (showPythonInterpreterAlert) {
                        display_alert(@"Too many Python scripts", @"There are too many Python interpreters running at the same time. Try closing some of them.");
                        IOS_TRACE(@"%@", @"Too many python scripts running simultaneously. Try closing some notebooks.\n");
                        showPythonInterpreterAlert = false;
                        currentSession->global_errno = ENOENT;
                    }
                    function = &too_many_scripts;
                    functionName = @"notAValidCommand";
                    argv[0][0] = 'x'; // prevent reinitialization in cleanup_function
                } else {
                    // Successfully acquired slot
                    int numInterpreter = ios_interp_get_slot_number(handle);
                    params->interp_handle = handle;
                    params->numInterpreter = numInterpreter;  // For backward compat

                    if ((numInterpreter == 0) && (strlen(argv[0]) > 7)) {
                        // python3.x creates issues, so we truncate to 'python3'
                        argv[0][7] = 0;
                    }
                    if (numInterpreter > 0) {
                        if ([commandName isEqualToString: @"python"]) {
                            // Add space for an extra letter at the end of "python" (+1 for "A", +1 for '\0')
                            argv[0] = realloc(argv[0], strlen(argv[0]) + 2);
                        }
                        char suffix[2];
                        suffix[0] = 'A' + (numInterpreter - 1);
                        suffix[1] = 0;
                        argv[0][6] = suffix[0];
                        argv[0][7] = 0;
                        commandName = [@"python" stringByAppendingString: [NSString stringWithCString: suffix encoding:NSUTF8StringEncoding]];
                        IOS_TRACE(@"Python new commandName: %s", commandName.UTF8String);
                        libraryName = [[commandName stringByAppendingString: @".framework/"] stringByAppendingString: commandName];
                        IOS_TRACE(@"Python new libraryName: %s", libraryName.UTF8String);
                    }
                }
            } else if ([commandName hasPrefix: @"perl"]) {
                // Ability to start multiple perl scripts (required for cpan):
                // start by increasing the number of the interpreter, until we're out.
                int numInterpreter = 0;
                if (currentPerlInterpreter < numPerlInterpreters) {
                    numInterpreter = currentPerlInterpreter;
                    currentPerlInterpreter++;
                } else {
                    while  (numInterpreter < numPerlInterpreters) {
                        if (PerlIsRunning[numInterpreter] == false) break;
                        numInterpreter++;
                    }
                    if (numInterpreter >= numPerlInterpreters) {
                        display_alert(@"Too many Perl scripts", @"There are too many Perl interpreters running at the same time. Try closing some of them.");
                        IOS_TRACE(@"%@", @"Too many perl scripts running simultaneously.\n");
                        function = &too_many_scripts;
                        functionName = @"notAValidCommand";
                        currentSession->global_errno = ENOENT;
                        argv[0][0] = 'x'; // prevent reinitialization in cleanup_function
                    }
                }
                if ((numInterpreter >= 0) && (numInterpreter < numPerlInterpreters)) {
                    params->numInterpreter = numInterpreter;
                    PerlIsRunning[numInterpreter] = true;
                    IOS_TRACE(@"Starting a Perl interpreter: %d", params->numInterpreter);
                    if (numInterpreter > 0) {
                        char suffix[2];
                        suffix[0] = 'A' + (numInterpreter - 1);
                        suffix[1] = 0;
                        commandName = [@"perl" stringByAppendingString: [NSString stringWithCString: suffix encoding:NSUTF8StringEncoding]];
                        libraryName = [libraryName stringByReplacingOccurrencesOfString:@"perl" withString:commandName];
                    }
                }
            } else if ([TeXcommands containsObject: commandName]) {
                // It's a TeX command. Ability to start multiple TeX commands (required for Tikz)
                // start by increasing the number of the interpreter, until we're out.
                int numInterpreter = 0;
                if (currentTeXInterpreter < numTeXInterpreters) {
                    numInterpreter = currentTeXInterpreter;
                    currentTeXInterpreter++;
                } else {
                    while  (numInterpreter < numTeXInterpreters) {
                        if (TeXIsRunning[numInterpreter] == false) break;
                        numInterpreter++;
                    }
                    if (numInterpreter >= numTeXInterpreters) {
                        display_alert(@"Too many TeX scripts", @"There are too many TeX interpreters running at the same time. Try closing some of them.");
                        IOS_TRACE(@"%@", @"Too many TeX scripts running simultaneously.\n");
                        function = &too_many_scripts;
                        functionName = @"notAValidCommand";
                        currentSession->global_errno = ENOENT;
                        argv[0][0] = 'x'; // prevent reinitialization in cleanup_function
                    }
                }
                if ((numInterpreter >= 0) && (numInterpreter < numTeXInterpreters)) {
                    params->numInterpreter = numInterpreter;
                    TeXIsRunning[numInterpreter] = true;
                    if (numInterpreter > 0) {
                        // There are multiple TeX commands, and they can start each other.
                        char suffix[2];
                        suffix[0] = 'A' + (numInterpreter - 1);
                        suffix[1] = 0;
                        // libraryName can be pdftex, luatex or luahbtex:
                        if ([libraryName hasPrefix: @"pdftex"]) {
                            NSString* newName = [@"pdftex" stringByAppendingString: [NSString stringWithCString: suffix encoding:NSUTF8StringEncoding]];
                            libraryName = [libraryName stringByReplacingOccurrencesOfString:@"pdftex" withString:newName];
                        } else if ([libraryName hasPrefix: @"luatex"]) {
                            NSString* newName = [@"luatex" stringByAppendingString: [NSString stringWithCString: suffix encoding:NSUTF8StringEncoding]];
                            libraryName = [libraryName stringByReplacingOccurrencesOfString:@"luatex" withString:newName];
                        } else if ([libraryName hasPrefix: @"luahbtex"]) {
                            NSString* newName = [@"luahbtex" stringByAppendingString: [NSString stringWithCString: suffix encoding:NSUTF8StringEncoding]];
                            libraryName = [libraryName stringByReplacingOccurrencesOfString:@"luahbtex" withString:newName];
                        } else if ([libraryName hasPrefix: @"xetex"]) {
                            NSString* newName = [@"xetex" stringByAppendingString: [NSString stringWithCString: suffix encoding:NSUTF8StringEncoding]];
                            libraryName = [libraryName stringByReplacingOccurrencesOfString:@"xetex" withString:newName];
                        } else if ([libraryName hasPrefix: @"xdvipdfmx"]) {
                            NSString* newName = [@"xdvipdfmx" stringByAppendingString: [NSString stringWithCString: suffix encoding:NSUTF8StringEncoding]];
                            libraryName = [libraryName stringByReplacingOccurrencesOfString:@"xdvipdfmx" withString:newName];
                        }
                    }
                }
            // dash: thread-local state in dash_ios, no multi-instance handling needed
            } else if ([commandName isEqualToString: @"ssh"] || [commandName isEqualToString: @"scp"] || [commandName isEqualToString: @"sftp"]) {
                // Ability to start multiple ssh commands:
                // start by increasing the number of the interpreter, until we're out.
                int numInterpreter = 0;
                if (currentSshCommand < numSshCommands) {
                    numInterpreter = currentSshCommand;
                    currentSshCommand++;
                } else {
                    NSDate *start = [NSDate date];
                    NSDate *now = [NSDate date];
                    NSTimeInterval timeInterval = [now timeIntervalSinceDate:start];
                    bool timeout = true;
                    while (timeInterval < 1) { // keep trying for 1 second
                        while  (numInterpreter < numSshCommands) {
                            if (sshIsRunning[numInterpreter] == false) {
                                timeout = false;
                                break;
                            }
                            numInterpreter++;
                        }
                        if (!timeout) break; // need to break twice!
                        numInterpreter = 0;
                        now = [NSDate date];
                        timeInterval = [now timeIntervalSinceDate:start];
                    }
                    if (timeout) {
                        display_alert(@"Too many ssh commands", @"There are too many ssh commands running at the same time. Try closing some of them.");
                        IOS_TRACE(@"%@", @"Too many ssh scripts running simultaneously.\n");
                        function = &too_many_scripts;
                        functionName = @"notAValidCommand";
                        currentSession->global_errno = ENOENT;
                        argv[0][0] = 'x'; // prevent reinitialization in cleanup_function
                    }
                }
                if ((numInterpreter >= 0) && (numInterpreter < numSshCommands)) {
                    params->numInterpreter = numInterpreter;
                    sshIsRunning[numInterpreter] = true;
                    IOS_TRACE(@"Starting a ssh command: %d", params->numInterpreter);
                    if (numInterpreter > 0) {
                        char suffix[2];
                        suffix[0] = 'A' + (numInterpreter - 1);
                        suffix[1] = 0;
                        commandName = [@"ssh_cmd" stringByAppendingString: [NSString stringWithCString: suffix encoding:NSUTF8StringEncoding]];
                        libraryName = [libraryName stringByReplacingOccurrencesOfString:@"ssh_cmd" withString:commandName];
                    }
                }
            } else if ([commandName isEqualToString: @"curl"]) {
                if (curlIsRunning) {
                    display_alert(@"Only one curl command at a time", @"Please wait for the other one to end.");
                    IOS_TRACE(@"%@", @"Too many curl commands running simultaneously.\n");
                    function = &too_many_scripts;
                    functionName = @"notAValidCommand";
                    currentSession->global_errno = ENOENT;
                    argv[0][0] = 'x'; // prevent reinitialization in cleanup_function
                } else {
                    curlIsRunning = true;
                }
            }
            // Don't load the function if we already set it to &too_many_scripts.
            if (function == NULL) {
                // Check direct function pointer registry first (bypasses dlsym).
                NSValue* registeredFunc = registeredCommandFunctions[commandName];
                if (registeredFunc != nil) {
                    function = [registeredFunc pointerValue];
                    IOS_TRACE(@"Using registered function pointer for %s", commandName.UTF8String);
                }
            }
            if (function == NULL) {
                if ([libraryName isEqualToString: @"SELF"]) handle = RTLD_SELF;  // commands defined in ios_system.framework
                else if ([libraryName isEqualToString: @"MAIN"]) handle = RTLD_MAIN_ONLY; // commands defined in main program
                else handle = dlopen(libraryName.UTF8String, RTLD_LAZY | RTLD_GLOBAL); // commands defined in dynamic library
                if (handle == NULL) {
                    char* errorLoading = strdup(dlerror());
                    fprintf(thread_stderr, "Failed loading %s from %s, cause = %s\n", commandName.UTF8String, libraryName.UTF8String, errorLoading);
                    IOS_TRACE(@"Failed loading %s from %s, cause = %s\n", commandName.UTF8String, libraryName.UTF8String, errorLoading);
                    NSString* fileLocation = [[NSBundle mainBundle] pathForResource:libraryName ofType:nil];
                    free(errorLoading);
                } else {
                    function = dlsym(handle, functionName.UTF8String);
                    // RTLD_MAIN_ONLY fail in some cases (iOS 18?), but RTLD_DEFAULT works:
                    if ((function == NULL) && (handle == RTLD_MAIN_ONLY))
                        function = dlsym(RTLD_DEFAULT, functionName.UTF8String);
                    IOS_TRACE(@"Loading %s from %s", functionName.UTF8String, libraryName.UTF8String);
                    if (function == NULL) {
                        char* errorLoading = strdup(dlerror());
                        fprintf(thread_stderr, "Failed loading %s from %s, cause = %s\n", functionName.UTF8String, libraryName.UTF8String, errorLoading);
                        IOS_TRACE(@"Failed loading %s from %s, cause = %s\n", commandName.UTF8String, libraryName.UTF8String, errorLoading);
                        free(errorLoading);
                    } else {
                        // Cache successful resolution for non-special commands
                        if (![commandName hasPrefix:@"python"] &&
                            ![commandName hasPrefix:@"perl"] &&
                            ![commandName hasPrefix:@"tex"] &&
                            ![commandName hasPrefix:@"latex"] &&
                            ![commandName isEqualToString:@"dash"] &&
                            ![commandName isEqualToString:@"sh"] &&
                            ![commandName hasPrefix:@"ssh"] &&
                            ![commandName isEqualToString:@"curl"]) {
                            commandResolutionCache[commandName] = @{
                                @"type": @"builtin",
                                @"library": libraryName,
                                @"function": functionName,
                                @"handle": [NSValue valueWithPointer:handle],
                                @"funcPtr": [NSValue valueWithPointer:function]
                            };
                            IOS_TRACE(@"Cached command: %s", commandName.UTF8String);
                        }
                    }
                }
            }
        }
        if (function == NULL) {
            function = &command_not_found;
            currentSession->global_errno = ENOENT;
            // function = dlsym(RTLD_SELF, "command_not_found");
        }
        if (function) {
            // We run the function in a thread because there are several
            // points where we can exit from a shell function.
            // Commands call pthread_exit instead of exit
            // thread is attached, could also be un-attached
            params->argc = argc;
            params->argv = argv;
            params->function = function;
            params->dlHandle = handle;
            params->isPipeIn = !borrowedStream(params->stdin);
            params->isPipeOut = !borrowedStream(params->stdout);
            if (params->stdout != NULL)
                IOS_TRACE(@"params->stdout: %d thread_stdout: %d \n", fileno(params->stdout), fileno(thread_stdout));
            if (params->stdin != NULL)
                IOS_TRACE(@"params->stdin: %d thread_stdin: %d \n", fileno(params->stdin), fileno(thread_stdin));
            params->isPipeErr = !borrowedStream(params->stderr) && params->stderr != params->stdout;
            params->storeRootThread = false;
            // params->session = currentSession;
            // Concurrent stages share the session status. A synchronous
            // caller needs this worker's result even if another exits first.
            void *workerResult = NULL;
            bool waitForWorker = joinMainThread || synchronousDispatch;
            params->waitForWorker = waitForWorker;
            params->pid = ios_currentPid();
            params->cancel = ios_cancel_capture();
            params->environment = ios_env_local();
            params->allowExport = !params->environment;
            if (!params->environment) params->environment = ios_env_snapshot();
            if (!params->environment) {
                discardCommand(params);
                free(originalCommand);
                ios_storeThreadId(0);
                return 1;
            }
            // Ensure sufficient file descriptor capacity (optimized: no per-command counting)
            // Set a high limit once rather than iterating through all FDs every command
            static bool fdLimitInitialized = false;
            if (!fdLimitInitialized) {
                // Set a generous initial limit to avoid needing to increase later
                getrlimit(RLIMIT_NOFILE, &limitFilesOpen);
                if (limitFilesOpen.rlim_cur < 4096) {
                    limitFilesOpen.rlim_cur = MIN(4096, limitFilesOpen.rlim_max);
                    setrlimit(RLIMIT_NOFILE, &limitFilesOpen);
                    IOS_TRACE(@"[Info] Set file descriptors limit to = %llu\n", limitFilesOpen.rlim_cur);
                }
                fdLimitInitialized = true;
            }
            IOS_TRACE(@"Starting command: %s, currentSession->isMainThread: %d", commandName.UTF8String, currentSession->isMainThread);
            if ([commandName isEqualToString:@"wasm"])
                startedPreparingWebAssemblyCommand();
            if (currentSession->isMainThread) {
                params->storeRootThread = true;
                // I'm still not sure why this is needed specially for dash and no other commands:
                // Needed for pipes
                if ([commandName isEqualToString: @"dash"]) {
                    params->storeRootThread = false;
                }
                // NSFileCoordinator removed - it was serializing all file commands
                // In concurrent execution, each session manages its own directory
                currentSession->isMainThread = false;

                // Create a fresh thread for this command
                // Using fresh threads avoids thread-local state accumulation issues
                pthread_t cmd_thread;

                free(originalCommand);
                // Unlock mutex before creating command thread - setup is done,
                // command execution should not block other commands
                pthread_mutex_unlock(&ios_system_mutex);
                *locked = false;

                retainWorkerCwd();
                int thread_err = pthread_create(&cmd_thread, NULL, run_function, params);
                if (thread_err != 0) {
                    releaseCwd(NULL);
                    IOS_TRACE(@"[ios_system] ERROR: Failed to create thread for command: %d", thread_err);
                    // Match the early-return pattern: clear the -1 sentinel so any
                    // wrapping ios_fork/ios_waitpid caller doesn't spin forever.
                    ios_storeThreadId(0);
                    currentSession->isMainThread = true;
                    discardCommand(params);
                    return 1;
                }

                // Wait for this process to finish if joinMainThread is set:
                if (waitForWorker) {
                    pthread_join(cmd_thread, &workerResult);
                    // If there are auxiliary processes, also wait for them:
                    if (currentSession->lastThreadId > 0) pthread_join(currentSession->lastThreadId, NULL);
                    currentSession->lastThreadId = 0;
                    currentSession->current_command_root_thread = 0;
                }
                // else: thread runs asynchronously, cleanup happens when thread exits

                currentSession->isMainThread = true;
                // Mutex already unlocked above, just return
                return waitForWorker ? (int)(intptr_t)workerResult : currentSession->global_errno;
            } else {
                IOS_TRACE(@"Starting command %s, global_errno= %d\n", command, currentSession->global_errno);
                // Don't send signal if not in main thread. Also, don't join threads
                // unless joinMainThread is set (e.g., for pipeline stages that need
                // synchronous completion before stream cleanup).

                // Create a fresh thread for this command (piped/background)
                pthread_t cmd_thread;
                pthread_attr_t attr;
                pthread_attr_init(&attr);

                // Only make detached if we're not going to wait
                if (!waitForWorker) {
                    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
                }

                free(originalCommand);
                // Unlock mutex before creating command thread - setup is done,
                // command execution should not block other commands
                pthread_mutex_unlock(&ios_system_mutex);
                *locked = false;

                retainWorkerCwd();
                int thread_err = pthread_create(&cmd_thread, &attr, run_function, params);
                pthread_attr_destroy(&attr);

                if (thread_err != 0) {
                    releaseCwd(NULL);
                    IOS_TRACE(@"[ios_system] ERROR: Failed to create thread for piped/background command: %d", thread_err);
                    // Same as the sync branch: clear the -1 sentinel so any
                    // wrapping ios_fork/ios_waitpid caller doesn't spin forever.
                    ios_storeThreadId(0);
                    discardCommand(params);
                    return 1;
                }

                // Wait for completion if joinMainThread is set (needed for pipeline stages)
                if (waitForWorker) {
                    pthread_join(cmd_thread, &workerResult);
                }

                return waitForWorker ? (int)(intptr_t)workerResult : currentSession->global_errno;
            }
        } else {
            fprintf(params->stderr, "%s: command not found\n", argv[0]);
            IOS_TRACE(@"%s: command not found\n", argv[0]);
            if ((handle != NULL) && (handle != RTLD_SELF)
                && (handle != RTLD_MAIN_ONLY)
                && (handle != RTLD_DEFAULT) && (handle != RTLD_NEXT))
                dlclose(handle);
            params->argc = argc;
            params->argv = argv;
            discardCommand(params);
            ios_storeThreadId(0);
            currentSession->global_errno = 127;
            // TODO: this should also raise an exception, for python scripts
        } // if (function)
    } else { // argc != 0
        ios_storeThreadId(0);
        free(dontExpand);
        params->argc = argc;
        params->argv = argv;
        discardCommand(params);
    }
    IOS_TRACE(@"returning from ios_system, global_errno= %d\n", currentSession->global_errno);
    free(originalCommand); // releases cmd, which was a strdup of inputCommand
    fflush(thread_stdin);
    fflush(thread_stdout);
    fflush(thread_stderr);
    pthread_mutex_unlock(&ios_system_mutex);
    *locked = false;
    return currentSession->global_errno;
}

NSArray<NSString *> * pathNormalizeArray(NSArray<NSString *> * parts, BOOL allowAboveRoot) {
  NSMutableArray<NSString *> * res = [[NSMutableArray alloc] init];
  for (NSString * p in parts) {
    // ignore empty parts
    if (p.length == 0 || [p isEqualToString:@"."] || [p isEqualToString:@"/"]) {
      continue;
    }
    
    if ([p isEqualToString: @".."]) {
      if (res.count && ![@".." isEqualToString: [res lastObject]]) {
        [res removeLastObject];
      } else if (allowAboveRoot) {
        [res addObject: p];
      }
     } else {
      [res addObject: p];
    }
  }
  
  return res;
}

NSString * pathNormalize(NSString *path) {
  BOOL isAbsolute = [path hasPrefix:@"/"];
  BOOL trailingSlash = [path hasSuffix:@"/"];
  
  NSString * result = [pathNormalizeArray([path pathComponents], !isAbsolute) componentsJoinedByString: @"/"];
  
  if (!result.length && !isAbsolute) {
    result = @".";
  }
  
  if (result.length && trailingSlash) {
    result = [result stringByAppendingString:@"/"];
  }
  
  return [(isAbsolute ? @"/" : @"") stringByAppendingString:result];
}


NSString * pathJoin(NSString * segmentA, NSString * segmentB) {
  NSMutableString *path = [[NSMutableString alloc] init];
  NSString * a = segmentA ?: @"";
  NSString * b = segmentB ?: @"";
  
  if ([b hasPrefix:@"/"]) {
    return pathNormalize(b);
  }
  
  if (a.length) {
    [path appendString: a];
    if (b.length) {
      [path appendString:@"/"];
      [path appendString:b];
    }
  } else if (b.length) {
    [path appendString: b];
  }
  
  return pathNormalize(path);
}

//
char* ios_getPythonLibraryName(void) {
    // Ability to start multiple python3 scripts, expanded for commands that start python3 as a dynamic library.
    // (mostly vim, right now)
    // start by increasing the number of the interpreter, until we're out.
    int numInterpreter = 0;
    if ((currentPythonInterpreter < numPythonInterpreters) && (!PythonIsRunning[currentPythonInterpreter])) {
        numInterpreter = currentPythonInterpreter;
        currentPythonInterpreter++;
    } else {
        while  (numInterpreter < numPythonInterpreters) {
            if (PythonIsRunning[numInterpreter] == false) break;
            numInterpreter++;
        }
        if (numInterpreter >= numPythonInterpreters) {
            // IOS_TRACE(@"ios_getPythonLibraryName: returning NULL\n");
            return NULL;
        } else {
            currentPythonInterpreter = numInterpreter;
        }
    }
    char* libraryName = NULL;
    if ((numInterpreter >= 0) && (numInterpreter < numPythonInterpreters)) {
        PythonIsRunning[numInterpreter] = true;
        if (numInterpreter > 0) {
            libraryName = strdup("pythonA");
            libraryName[6] = 'A' + (numInterpreter - 1);
        } else {
            libraryName = strdup("python3_ios");
        }
        IOS_TRACE(@"ios_getPythonLibraryName: returning %s\n", libraryName);
        return libraryName;
    }
    IOS_TRACE(@"ios_getPythonLibraryName: returning NULL\n");
    return NULL;
}

void ios_releasePythonLibraryName(char* name) {
    IOS_TRACE(@"ios_releasePythonLibraryName: releasing %s\n", name);
    char libNumber = name[6];
    if (libNumber == '3') PythonIsRunning[0] = false;
    else {
        libNumber -= 'A' - 1;
        if ((libNumber > 0) && (libNumber < MaxPythonInterpreters))
            PythonIsRunning[libNumber] = false;
    }
    free(name);
}

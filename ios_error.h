//
//  error.h
//  shell_cmds_ios
//
//  Created by Nicolas Holzschuch on 16/06/2017.
//  Copyright © 2017 Nicolas Holzschuch. All rights reserved.
//

#ifndef ios_error_h
#define ios_error_h

#ifdef __cplusplus
extern "C" {
#endif

#include <unistd.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <pthread.h>
#include <stdbool.h>
#include <sys/select.h>
#include <time.h>
#include <sys/signal.h>
#include <poll.h>
#include <locale.h>
#include <wchar.h>

// Bundled commands share the ios_system getopt implementation. Resolve its
// parser state through per-thread accessors after the SDK declarations above.
int *ios_optind_ptr(void);
int *ios_opterr_ptr(void);
int *ios_optopt_ptr(void);
int *ios_optreset_ptr(void);
char **ios_optarg_ptr(void);
#ifndef IOS_GETOPT_NO_REMAP
#define optind (*ios_optind_ptr())
#define opterr (*ios_opterr_ptr())
#define optopt (*ios_optopt_ptr())
#define optreset (*ios_optreset_ptr())
#define optarg (*ios_optarg_ptr())
#endif

/* #define errx compileError
#define err compileError
#define warn compileError
#define warnx compileError
#ifndef printf
#define printf(...) fprintf (thread_stdout, ##__VA_ARGS__)
#endif */

#define putchar(a) fputc(a, thread_stdout)
#define getchar() fgetc(thread_stdin)
// these functions are defined differently in C++. The #define approach breaks things.
#ifndef __cplusplus
  #define getwchar() fgetwc(thread_stdin)
  #define putwchar(a) fputwc(a, thread_stdout)
  // Legacy command code expects printable wide characters on iOS:
  #define iswprint(a) 1
  // Command code borrows the three streams. The dispatcher owns cleanup.
  int ios_command_close(int fd);
  int ios_command_fclose(FILE *stream);
  bool ios_command_path_allowed(const char *path);
  int ios_command_open(const char *path, int flags, ...);
  FILE *ios_command_fopen(const char *path, const char *mode);
  #define open ios_command_open
  #define fopen ios_command_fopen
  #define close ios_command_close
  #define fclose ios_command_fclose
  #define write ios_write
  #define read ios_read
  #define select ios_select
  #define pselect ios_pselect
  #define poll ios_poll
  #define sleep ios_sleep
  #define usleep ios_usleep
  #define nanosleep ios_nanosleep
  #define fwrite ios_fwrite
  #define fread ios_fread
  #undef getc
  #define getc ios_fgetc
  #define getline ios_getline
  #define getdelim ios_getdelim
  #define fgetln ios_fgetln
  #define fgetwln ios_fgetwln
  #define fgetc ios_fgetc
  #define fgets ios_fgets
  #define puts ios_puts
  #define fputs ios_fputs
  #define fputc ios_fputc
  #define putw ios_putw
  #define putp ios_putp
  #define fflush ios_fflush
  #define abort() ios_exit(1)
#endif

// Thread-local input and output streams
extern __thread FILE* thread_stdin;
extern __thread FILE* thread_stdout;
extern __thread FILE* thread_stderr;

#define exit ios_exit
#define _exit ios_exit
#define kill ios_killpid
#define _kill ios_killpid
#define killpg ios_killpid
#define popen ios_popen
#define pclose ios_pclose
#define system ios_system
#define execv ios_execv
#define execvp ios_execv
#define execve ios_execve
#define dup2 ios_dup2
char *ios_command_setlocale(int category, const char *name);
#define setlocale ios_command_setlocale
#define getenv ios_getenv
#define setenv ios_setenv
#define unsetenv ios_unsetenv
#define putenv ios_putenv
#define fchdir ios_fchdir
#define signal ios_signal
int ios_sigaction(int, const struct sigaction *, struct sigaction *);
#define sigaction(...) ios_sigaction(__VA_ARGS__)
#define ioctl ios_ioctl

extern int ios_executable(const char* cmd); // is this command part of the "shell" commands?
extern int ios_system(const char* inputCmd); // execute this command (executable file or builtin command)
extern FILE *ios_popen(const char *command, const char *type); // Execute this command and pipe the result
extern int ios_kill(void); // kill the current running command
extern int ios_kill_session(const void* sessionId); // kill command in specific session (thread-safe)
extern int ios_killpid(pid_t pid, int sig); // kill the current running command

extern void ios_exit(int errorCode) __dead2; // set error code and exits from the thread.
extern int ios_execv(const char *path, char* const argv[]);
extern int ios_execve(const char *path, char* const argv[], char** envlist);
extern int ios_dup2(int fd1, int fd2);
extern char * ios_getenv(const char *name);
extern int ios_setenv(const char* variableName, const char* value, int overwrite);
int ios_unsetenv(const char* variableName);
extern int ios_putenv(char *string);
extern char** environmentVariables(pid_t pid);

extern int ios_isatty(int fd);
extern pthread_t ios_getLastThreadId(void);  // deprecated
extern pthread_t ios_getThreadId(pid_t pid);
extern void ios_storeThreadId(pthread_t thread);
extern void ios_releaseThread(pthread_t thread);
extern void ios_releaseThreadId(pid_t pid);
extern pid_t ios_currentPid(void);
extern int ios_getCommandStatus(void);
extern const char* ios_progname(void);
extern pid_t ios_fork(void);
extern void ios_waitpid(pid_t pid);
extern pid_t ios_full_waitpid(pid_t pid, int *stat_loc, int options);
extern void ios_setCurrentPid(pid_t pid);

// Catch signal definition:
extern int canSetSignal(void);
extern sig_t ios_signal(int signal, sig_t function);


extern int ios_fchdir(const int fd);
extern int ios_ioctl(int fd, unsigned long request, void* arg);
extern ssize_t ios_write(int fildes, const void *buf, size_t nbyte);
extern ssize_t ios_read(int fildes, void *buf, size_t nbyte);
extern int ios_select(int nfds, fd_set *restrict readfds, fd_set *restrict writefds, fd_set *restrict errorfds, struct timeval *restrict timeout);
extern int ios_pselect(int nfds, fd_set *restrict readfds, fd_set *restrict writefds, fd_set *restrict errorfds, const struct timespec *restrict timeout, const sigset_t *restrict sigmask);
extern int ios_poll(struct pollfd fds[], nfds_t nfds, int timeout);
extern unsigned int ios_sleep(unsigned int seconds);
extern int ios_usleep(useconds_t usec);
extern int ios_nanosleep(const struct timespec *rqtp, struct timespec *rmtp);
extern size_t ios_fwrite(const void *ptr, size_t size, size_t nitems, FILE *stream);
extern size_t ios_fread(void *ptr, size_t size, size_t nitems, FILE *stream);
extern int ios_fgetc(FILE *stream);
extern char *ios_fgets(char *restrict s, int size, FILE *restrict stream);
extern int ios_puts(const char *s);
extern int ios_fputs(const char* s, FILE *stream);
extern int ios_fputc(int c, FILE *stream);
extern int ios_putw(int w, FILE *stream);
extern int ios_fflush(FILE *stream);
extern int ios_getstdin(void);
extern int ios_gettty(void);
extern int ios_sessionCancelFD(void);
extern bool ios_sessionCancelRequested(void);
extern void ios_sessionClearCancel(void);
extern int ios_opentty(void);
extern void ios_closetty(void);
extern void ios_stopInteractive(void);
extern void ios_startInteractive(void);
extern int ios_storeInteractive(void);
// Communication between dash and ios_system:
extern const char* ios_expandtilde(const char *login);
extern void ios_activateChildStreams(FILE** old_stdin, FILE** old_stdout,  FILE ** old_stderr);
extern const char* ios_getBookmarkedVersion(const char* p);

ssize_t ios_getdelim(char **line, size_t *capacity, int delimiter, FILE *stream);
ssize_t ios_getline(char **line, size_t *capacity, FILE *stream);
char *ios_fgetln(FILE *stream, size_t *length);
wchar_t *ios_fgetwln(FILE *stream, size_t *length);

extern int ios_pclose(FILE *stream);

/* Yield cwd only around waits that perform no relative filesystem I/O. */
bool ios_command_suspend_cwd(void);
int ios_command_resume_cwd(void);

#ifdef __cplusplus
}
#endif
#endif /* ios_error_h */

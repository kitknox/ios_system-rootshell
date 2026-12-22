#import <ios_system/ios_system.h>
#include "../ios_error.h"
#undef printf
#undef fprintf
#undef fopen
#undef fclose
#undef read
#undef write
#undef close
#undef fflush
#undef usleep
#undef chdir
#undef setlocale
#undef ioctl
#include <assert.h>
#include <malloc/malloc.h>
#include <sys/stat.h>
#include <sys/ioctl.h>
#include <stdatomic.h>
static dispatch_semaphore_t readerStarted, holding, gate, cleaned, childStarted;
static int terminalInputFD;

static const char A, B, Fault;
static _Atomic(bool) failLineAllocation;
static _Atomic(size_t) allocationThreshold;
static _Atomic(int) allocationFailures;
static _Atomic(int) countedReadFD = -1;
static _Atomic(int) bulkReadCalls;
void ios_test_record_read(int fd, size_t size) {
    if (fd == atomic_load(&countedReadFD)) atomic_fetch_add(&bulkReadCalls, 1);
}
bool ios_test_fail_line_allocation(size_t size) {
    if (!atomic_load(&failLineAllocation)) return false;
    bool expected = true;
    if (thread_context == &Fault && size >= atomic_load(&allocationThreshold) &&
        atomic_compare_exchange_strong(&failLineAllocation, &expected, false)) {
        atomic_fetch_add(&allocationFailures, 1);
        return true;
    }
    return false;
}
static NSString *root;
static NSString *path(NSString *name) { return [root stringByAppendingPathComponent:name]; }
static void put(NSString *name, NSString *text) {
    assert([text writeToFile:path(name) atomically:NO encoding:NSUTF8StringEncoding error:NULL]);
}
static NSString *contents(NSString *name) {
    return [NSString stringWithContentsOfFile:path(name) encoding:NSUTF8StringEncoding error:NULL];
}
static NSString *run(NSString *command) {
    fprintf(stderr, "Native regression %s\n", command.UTF8String);
    FILE *out = tmpfile();
    assert(out);
    ios_setStreams(stdin, out, stderr);
    assert(ios_system(command.UTF8String) == 0);
    ios_setStreams(stdin, stdout, stderr);
    rewind(out);
    NSMutableData *data = [NSMutableData data];
    char bytes[8192]; size_t n;
    while ((n = fread(bytes, 1, sizeof(bytes), out))) [data appendBytes:bytes length:n];
    assert(!ferror(out));
    fclose(out);
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}
static int descriptors(void) {
    int count = 0;
    for (int i = 0; i < 4096; i++) if (fcntl(i, F_GETFD) >= 0) count++;
    return count;
}
static void waitDone(ios_command_t *command) {
    uint64_t end = clock_gettime_nsec_np(CLOCK_MONOTONIC) + 5 * NSEC_PER_SEC;
    while (!ios_command_try_wait(command, NULL)) {
        assert(clock_gettime_nsec_np(CLOCK_MONOTONIC) < end);
        usleep(1000);
    }
}
static NSString *output(FILE *file) {
    char bytes[4096];
    ssize_t n = pread(fileno(file), bytes, sizeof(bytes), 0);
    assert(n >= 0);
    return [[NSString alloc] initWithBytes:bytes length:n encoding:NSUTF8StringEncoding];
}
static void waitOutput(FILE *file, NSString *text) {
    uint64_t end = clock_gettime_nsec_np(CLOCK_MONOTONIC) + 5 * NSEC_PER_SEC;
    while (![output(file) containsString:text]) {
        assert(clock_gettime_nsec_np(CLOCK_MONOTONIC) < end);
        usleep(1000);
    }
}
static void cancellation(void) {
    for (NSString *command in @[@"awk 'BEGIN { while (1) {} }'", @"sed -e :x -e 'b x' small"]) {
        ios_async_options_t opts = ios_async_default_options();
        opts.session = (void *)&A;
        ios_command_t *handle = ios_system_async(command.UTF8String, &opts);
        assert(handle);
        usleep(100000);
        assert(ios_command_kill(handle) == 0);
        waitDone(handle);
        assert(ios_command_get_status(handle) == IOS_CMD_KILLED);
        assert(ios_command_wait(handle) == 130);
        ios_command_release(handle);
    }
    assert([run(@"echo recovered") isEqualToString:@"recovered\n"]);
}
static void popenTests(void) {
    put(@"large", [[@"" stringByPaddingToLength:200000 withString:@"x" startingAtIndex:0] stringByAppendingString:@"\n"]);
    assert([run(@"awk 'BEGIN { \"cat large\" | getline x; print length(x); close(\"cat large\") }'") isEqualToString:@"200000\n"]);
    assert([run(@"awk 'BEGIN { print \"hello\" | \"cat\"; close(\"cat\") }'") isEqualToString:@"hello\n"]);
    assert(run(@"awk 'BEGIN { print \"hello\" | \"wc -c\"; close(\"wc -c\") }'").intValue == 6);
    FILE *stream = ios_popen("echo done; nosuchcmd", "r");
    assert(stream && fileno(stream) >= 0);
    char line[32]; assert(fgets(line, sizeof(line), stream));
    assert(strcmp(line, "done\n") == 0);
    assert(ios_pclose(stream) == (127 << 8));
    assert([run(@"awk 'BEGIN { print \"ok\" | \"cat | cat\"; close(\"cat | cat\") }'") isEqualToString:@"ok\n"]);
}
static void redirections(void) {
    put(@"out", @"old\n"); put(@">", @"sentinel\n");
    run(@"echo new >> out 2>&1");
    assert([contents(@"out") isEqualToString:@"old\nnew\n"]);
    assert([contents(@">") isEqualToString:@"sentinel\n"]);
    run(@"echo one > out two");
    assert([contents(@"out") isEqualToString:@"one two\n"]);
    run(@"> out echo leading");
    assert([contents(@"out") isEqualToString:@"leading\n"]);
    run(@"echo first > unused > out");
    assert([contents(@"unused") isEqualToString:@""]);
    assert([contents(@"out") isEqualToString:@"first\n"]);
    run(@"echo quoted > 'space name'");
    assert([contents(@"space name") isEqualToString:@"quoted\n"]);
    FILE *out = tmpfile(), *err = tmpfile(); assert(out && err);
    ios_setStreams(stdin, out, err);
    assert(ios_system("nosuchcmd 2>&1 > out") == 127);
    assert([output(out) containsString:@"command not found"]);
    assert([output(err) isEqualToString:@""]);
    assert(ios_system("nosuchcmd | cat |& cat") == 0);
    assert([output(err) containsString:@"command not found"]);
    ios_setStreams(stdin, stdout, stderr);
    fclose(out); fclose(err);
}
static void redirectionCompatibility(void) {
    run(@"echo merged >& 'merged output'");
    assert([contents(@"merged output") isEqualToString:@"merged\n"]);
    assert([run(@"echo discarded >&-") isEqualToString:@""]);
    assert([run(@"cat <&-") isEqualToString:@""]);
    FILE *err = tmpfile(); assert(err); ios_setStreams(stdin, stdout, err);
    assert(ios_system("nosuchcmd 2>&-") == 127);
    assert([output(err) isEqualToString:@""]);
    assert(ios_system("echo x 2> redirected-error > missing-directory/out") == 1);
    assert([contents(@"redirected-error") containsString:@"redirection failed"]);
    assert([output(err) isEqualToString:@""]);
    assert(ios_system("echo x 2>&3") == 1);
    assert([output(err) containsString:@"redirection failed"]);
    ios_setStreams(stdin, stdout, stderr); fclose(err);
}
static void readiness(void) {
    int fds[2]; assert(pipe(fds) == 0);
    fd_set set; FD_ZERO(&set); FD_SET(fds[0], &set);
    struct timeval timeout = {0};
    assert(ios_select(fds[0] + 1, &set, NULL, NULL, &timeout) == 0);
    assert(!FD_ISSET(fds[0], &set));
    FD_SET(fds[0], &set);
    struct timespec interval = {0};
    assert(ios_pselect(fds[0] + 1, &set, NULL, NULL, &interval, NULL) == 0);
    assert(!FD_ISSET(fds[0], &set));
    struct pollfd pollfd = {fds[0], POLLIN, POLLIN};
    assert(ios_poll(&pollfd, 1, 0) == 0 && !pollfd.revents);
    close(fds[0]); close(fds[1]);
}
static void resources(void) {
    put(@"empty", @"");
    put(@"sed-script", [@"" stringByPaddingToLength:7000 withString:@"s/a/b/\n" startingAtIndex:0]);
    NSMutableString *patterns = [NSMutableString string];
    for (int i = 0; i < 100; i++) [patterns appendFormat:@"pattern%d\n", i];
    put(@"patterns", patterns);
    put(@"bad-script", @"w log\n[\n");
    for (NSString *command in @[@"sed -f sed-script empty", @"sed -f bad-script empty", @"grep -E -f patterns empty", @"sed -e 'w log' -e '[' empty", @"sed -e 's/a/b/w log' -e '[' empty", @"sed 's/[//' empty", @"awk 'BEGIN { print \"hello\" | \"cat\"; nosuch() }'"]) {
        FILE *err = tmpfile(), *discard = tmpfile(); assert(err && discard);
        ios_setStreams(stdin, discard, err);
        ios_system(command.UTF8String);
        int before = descriptors();
        malloc_statistics_t start, end;
        malloc_zone_statistics(NULL, &start);
        for (int i = 0; i < 50; i++) { @autoreleasepool { ios_system(command.UTF8String); } }
        malloc_zone_statistics(NULL, &end);
        assert(descriptors() == before);
#if !__has_feature(address_sanitizer)
        assert(end.size_in_use < start.size_in_use + 2 * 1024 * 1024);
#endif
        ios_setStreams(stdin, stdout, stderr);
        fclose(err); fclose(discard);
    }
}
static void cleanupRelative(void *unused) {
    ios_isatty(0); ios_isatty(1);
    assert(ios_getstdin() == -1);
    assert(ios_gettty() == -1);
    struct winsize size;
    assert(ios_ioctl(fileno(thread_stdout), TIOCGWINSZ, &size) == 0);
    assert(unlink("cleanup") == 0);
}
static void cleanupFinished(ios_command_t *command, int code, void *unused) {
    dispatch_semaphore_signal(cleaned);
}
static int waitCommand(int argc, char **argv) {
    if (argc > 1 && !strcmp(argv[1], "terminal")) {
        assert(ios_isatty(0) && ios_isatty(2));
        assert(ios_isatty(1) == (argc == 2));
        assert(ios_getstdin() == terminalInputFD);
        return 0;
    }
    if (argc > 1 && !strcmp(argv[1], "keyboard")) {
        char line[32]; assert(ios_fgets(line, sizeof(line), thread_stdin));
        fputs(line, thread_stdout); return 0;
    }
    if (argc > 1 && !strcmp(argv[1], "replace")) {
        char directory[PATH_MAX]; assert(getcwd(directory, sizeof(directory)));
        assert(strcmp(directory, ios_getenv("PWD")) == 0);
        FILE *file = ios_command_fopen("replacement", "w"); assert(file);
        fputs("new command\n", file); fclose(file); return 0;
    }
    if (argc > 1 && !strcmp(argv[1], "nested")) return ios_system("touch pause");
    if (argc > 1 && !strcmp(argv[1], "hold")) {
        dispatch_semaphore_signal(holding);
        dispatch_semaphore_wait(gate, DISPATCH_TIME_FOREVER);
        return 0;
    }
    if (argc > 1 && !strcmp(argv[1], "active-cleanup")) {
        dispatch_semaphore_signal(holding);
        dispatch_semaphore_wait(gate, DISPATCH_TIME_FOREVER);
        assert(unlink("cleanup") == 0);
        return ios_sessionCancelRequested() ? 130 : 0;
    }
    if (argc > 1 && !strcmp(argv[1], "pause")) {
        dispatch_semaphore_signal(childStarted);
        ios_usleep(5000000);
        return ios_sessionCancelRequested() ? 130 : 0;
    }
    if (argc > 1 && !strcmp(argv[1], "read-cleanup")) {
        int result;
        pthread_cleanup_push(cleanupRelative, NULL);
        dispatch_semaphore_signal(readerStarted);
        char line[32];
        result = ios_fgets(line, sizeof(line), thread_stdin) ? 0 : 130;
        pthread_cleanup_pop(1);
        return result;
    }
    if (argc > 1 && !strcmp(argv[1], "cwd")) {
        char line[32];
        if (!ios_fgets(line, sizeof(line), thread_stdin)) return 130;
        FILE *file = ios_command_fopen("after", "w");
        assert(file); fputs("correct directory\n", file); fclose(file);
        return 0;
    }
    ios_usleep(500000);
    return ios_sessionCancelRequested() ? 130 : 0;
}
static void waitingInput(void) {
    registerCommandFunction(@"touch", waitCommand);
    for (NSString *command in @[@"cat", @"grep x", @"awk '{ print }'", @"sed -n p", @"uniq", @"sort", @"touch"]) {
        int fds[2]; assert(pipe(fds) == 0);
        FILE *input = fdopen(fds[0], "r"), *out = tmpfile(), *other = tmpfile();
        assert(input && out && other);
        ios_async_options_t opts = ios_async_default_options();
        opts.session = (void *)&A; opts.input = input; opts.output = out;
        ios_command_t *blocked = ios_system_async(command.UTF8String, &opts);
        assert(blocked);
        assert(write(fds[1], "partial", 7) == 7);
        usleep(100000);
        ios_switchSession(&B);
        ios_setDirectoryURL([NSURL fileURLWithPath:path(@"other")]);
        opts.session = (void *)&B; opts.input = NULL; opts.output = other;
        ios_command_t *next = ios_system_async("cat watch", &opts);
        assert(next); waitDone(next);
        assert(ios_command_wait(next) == 0);
        assert([output(other) isEqualToString:@"other session\n"]);
        ios_command_release(next);
        assert(ios_command_kill(blocked) == 0);
        close(fds[1]); waitDone(blocked);
        ios_command_release(blocked);
        fclose(input); fclose(out); fclose(other);
        ios_switchSession(&A);
    }
}
static void reacquisitionCancellation(void) {
    for (int mode = 0; mode < 3; mode++) {
        bool timed = mode == 1;
        readerStarted = dispatch_semaphore_create(0); holding = dispatch_semaphore_create(0);
        gate = dispatch_semaphore_create(0); cleaned = dispatch_semaphore_create(0);
        put(@"cleanup", @"session A"); put(@"other/cleanup", @"session B");
        int fds[2]; assert(pipe(fds) == 0);
        FILE *input = fdopen(fds[0], "r"), *out = tmpfile(); assert(input && out);
        ios_setStreams(input, out, stderr); ios_settty(input);
        ios_async_options_t opts = ios_async_default_options();
        opts.session = (void *)&A; opts.input = input; opts.output = out;
        opts.callback = cleanupFinished; opts.timeout_ms = timed ? 500 : -1;
        ios_command_t *reader = ios_system_async("touch read-cleanup", &opts); assert(reader);
        assert(dispatch_semaphore_wait(readerStarted, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
        ios_switchSession(&B); ios_setDirectoryURL([NSURL fileURLWithPath:path(@"other")]);
        opts = ios_async_default_options(); opts.session = (void *)&B;
        ios_command_t *owner = ios_system_async("touch hold", &opts); assert(owner);
        assert(dispatch_semaphore_wait(holding, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
        assert(write(fds[1], "ready\n", 6) == 6);
        usleep(50000);
        if (!timed) assert((mode == 2 ? ios_kill_session(&A) : ios_command_kill(reader)) == 0);
        waitDone(reader);
        assert(ios_command_wait(reader) == (timed ? -1 : 130));
        assert(ios_command_get_status(reader) == (timed ? IOS_CMD_TIMEOUT : IOS_CMD_KILLED));
        assert(dispatch_semaphore_wait(cleaned, DISPATCH_TIME_NOW) != 0);
        fclose(input); fclose(out); close(fds[1]); ios_command_release(reader);
        // Caller streams and handle may disappear while safe cleanup is parked.
        assert([contents(@"other/cleanup") isEqualToString:@"session B"]);
        ios_switchSession(&A);
        ios_setDirectoryURL([NSURL fileURLWithPath:path(@"other")]);
        ios_setStreams(stdin, stdout, stderr); ios_settty(stdin);
        opts = ios_async_default_options(); opts.session = (void *)&A;
        ios_command_t *next = ios_system_async("touch replace", &opts); assert(next);
        usleep(100000); assert(!ios_command_try_wait(next, NULL));
        dispatch_semaphore_signal(gate); waitDone(owner); ios_command_release(owner);
        assert(dispatch_semaphore_wait(cleaned, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0);
        waitDone(next); assert(ios_command_wait(next) == 0); ios_command_release(next);
        assert(![NSFileManager.defaultManager fileExistsAtPath:path(@"cleanup")]);
        assert([contents(@"other/cleanup") isEqualToString:@"session B"]);
        assert([contents(@"other/replacement") isEqualToString:@"new command\n"]);
        assert(![NSFileManager.defaultManager fileExistsAtPath:path(@"replacement")]);
        ios_switchSession(&A);
        ios_setDirectoryURL([NSURL fileURLWithPath:root]);
        ios_setStreams(stdin, stdout, stderr); ios_settty(stdin);
    }
}
static void terminalIdentity(void) {
    FILE *input = tmpfile(), *out = tmpfile(), *err = tmpfile(); assert(input && out && err);
    terminalInputFD = fileno(input);
    ios_setStreams(input, out, err);
    for (NSString *command in @[@"touch terminal", @"touch terminal redirected > terminal-output"]) {
        ios_async_options_t opts = ios_async_default_options();
        opts.session = (void *)&A; opts.input = input; opts.output = out; opts.error = err;
        ios_command_t *handle = ios_system_async(command.UTF8String, &opts); assert(handle);
        assert(ios_command_wait(handle) == 0); ios_command_release(handle);
    }
    ios_setStreams(stdin, stdout, stderr); fclose(input); fclose(out); fclose(err);
    int fds[2]; assert(pipe(fds) == 0);
    input = fdopen(fds[0], "r"); out = tmpfile(); assert(input && out);
    assert(write(fds[1], "keyboard input\n", 15) == 15); close(fds[1]);
    ios_setStreams(input, out, stderr);
    ios_async_options_t opts = ios_async_default_options();
    opts.session = (void *)&A; opts.input = input; opts.output = out;
    ios_command_t *handle = ios_system_async("echo item | xargs -o touch keyboard", &opts); assert(handle);
    waitDone(handle); assert(ios_command_wait(handle) == 0); ios_command_release(handle);
    assert([output(out) isEqualToString:@"keyboard input\n"]);
    ios_setStreams(stdin, stdout, stderr); fclose(input); fclose(out);
}
static void activeCancellation(void) {
    for (bool timed = false;; timed = true) {
        holding = dispatch_semaphore_create(0); gate = dispatch_semaphore_create(0);
        put(@"cleanup", @"old command");
        ios_async_options_t opts = ios_async_default_options();
        opts.session = (void *)&A; opts.timeout_ms = timed ? 100 : -1;
        ios_command_t *active = ios_system_async("touch active-cleanup", &opts); assert(active);
        assert(dispatch_semaphore_wait(holding, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
        if (timed) { waitDone(active); assert(ios_command_wait(active) == -1); }
        else {
            assert(ios_command_kill(active) == 0);
            usleep(100000); assert(!ios_command_try_wait(active, NULL));
        }
        ios_setDirectoryURL([NSURL fileURLWithPath:path(@"other")]);
        opts = ios_async_default_options(); opts.session = (void *)&A;
        ios_command_t *next = timed ? ios_system_async("touch replace", &opts) : NULL;
        if (next) { usleep(100000); assert(!ios_command_try_wait(next, NULL)); }
        dispatch_semaphore_signal(gate); waitDone(active);
        assert(ios_command_wait(active) == (timed ? -1 : 130)); ios_command_release(active);
        if (!next) next = ios_system_async("touch replace", &opts);
        assert(next); waitDone(next); assert(ios_command_wait(next) == 0); ios_command_release(next);
        assert(![NSFileManager.defaultManager fileExistsAtPath:path(@"cleanup")]);
        assert([contents(@"other/replacement") isEqualToString:@"new command\n"]);
        ios_setDirectoryURL([NSURL fileURLWithPath:root]);
        if (timed) break;
    }
}
static void recursiveWaits(void) {
    extern bool joinMainThread;
    bool savedJoin = joinMainThread;
    put(@"watch", @"ready\n");
    for (NSString *command in @[@"tail -f -n +1 watch && echo done", @"tail -f -n +1 watch ; echo done", @"echo $(touch pause)", @"touch nested", @"awk 'BEGIN { print \"x\" | \"touch pause\"; close(\"touch pause\") }'"]) {
        joinMainThread = [command containsString:@"nested"] ? false : savedJoin;
        childStarted = dispatch_semaphore_create(0); cleaned = dispatch_semaphore_create(0);
        FILE *out = tmpfile(), *other = tmpfile(); assert(out && other);
        ios_async_options_t opts = ios_async_default_options();
        opts.session = (void *)&A; opts.output = out; opts.callback = cleanupFinished;
        ios_command_t *blocked = ios_system_async(command.UTF8String, &opts); assert(blocked);
        if (![command containsString:@"tail"])
            assert(dispatch_semaphore_wait(childStarted, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
        else waitOutput(out, @"ready\n");
        ios_switchSession(&B); ios_setDirectoryURL([NSURL fileURLWithPath:path(@"other")]);
        opts = ios_async_default_options(); opts.session = (void *)&B; opts.output = other; opts.timeout_ms = 500;
        ios_command_t *next = ios_system_async("cat watch", &opts); assert(next);
        assert(ios_command_wait(next) == 0); ios_command_release(next);
        assert([output(other) isEqualToString:@"other session\n"]);
        assert(!ios_command_try_wait(blocked, NULL));
        assert(ios_command_kill(blocked) == 0); waitDone(blocked);
        ios_command_release(blocked);
        assert(dispatch_semaphore_wait(cleaned, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0);
        assert(![output(out) containsString:@"done"]);
        fclose(out); fclose(other); ios_switchSession(&A);
    }
    joinMainThread = savedJoin;
}
static void renamedDirectory(void) {
    assert([NSFileManager.defaultManager createDirectoryAtPath:path(@"moving") withIntermediateDirectories:NO attributes:nil error:NULL]);
    ios_setDirectoryURL([NSURL fileURLWithPath:path(@"moving")]);
    int fds[2]; assert(pipe(fds) == 0);
    FILE *input = fdopen(fds[0], "r"); assert(input);
    ios_async_options_t opts = ios_async_default_options();
    opts.session = (void *)&A; opts.input = input;
    ios_command_t *blocked = ios_system_async("touch cwd", &opts); assert(blocked);
    usleep(100000);
    assert(rename(path(@"moving").fileSystemRepresentation, path(@"moved").fileSystemRepresentation) == 0);
    assert(write(fds[1], "resume\n", 7) == 7);
    waitDone(blocked); assert(ios_command_wait(blocked) == 0);
    ios_command_release(blocked); close(fds[1]); fclose(input);
    assert([contents(@"moved/after") isEqualToString:@"correct directory\n"]);
    assert(![NSFileManager.defaultManager fileExistsAtPath:path(@"other/after")]);
    ios_setDirectoryURL([NSURL fileURLWithPath:root]);
}
static void following(void) {
    for (NSString *flag in @[@"-f", @"-F"]) {
        put(@"watch", @"ready\n");
        FILE *out = tmpfile(); assert(out); setvbuf(out, NULL, _IONBF, 0);
        ios_async_options_t opts = ios_async_default_options();
        opts.session = (void *)&A; opts.output = out;
        ios_command_t *tail = ios_system_async([[NSString stringWithFormat:@"tail %@ -n +1 watch", flag] UTF8String], &opts);
        assert(tail); waitOutput(out, @"ready\n");
        ios_switchSession(&B);
        ios_setDirectoryURL([NSURL fileURLWithPath:path(@"other")]);
        FILE *other = tmpfile(); assert(other);
        opts.session = (void *)&B; opts.output = other;
        ios_command_t *next = ios_system_async("cat watch", &opts);
        assert(next); waitDone(next);
        assert(ios_command_wait(next) == 0);
        assert([output(other) isEqualToString:@"other session\n"]);
        ios_command_release(next); fclose(other);
        FILE *append = fopen(path(@"watch").fileSystemRepresentation, "a");
        assert(append); fputs("appended\n", append); fclose(append);
        waitOutput(out, @"appended\n");
        if ([flag isEqualToString:@"-F"]) {
            assert(rename(path(@"watch").fileSystemRepresentation, path(@"watch.old").fileSystemRepresentation) == 0);
            put(@"watch", @"rotated\n"); waitOutput(out, @"rotated\n");
        }
        assert(ios_command_kill(tail) == 0); waitDone(tail);
        ios_command_release(tail); fclose(out);
        ios_switchSession(&A);
    }
}
static void allocationErrors(void) {
    if (!getenv("IOS_LINE_ALLOCATION_FAULTS")) return;
    void *savedContext = thread_context;
    ios_switchSession(&Fault); ios_setDirectoryURL([NSURL fileURLWithPath:root]);
    thread_context = (void *)&Fault;
    FILE *input = tmpfile(); assert(input); fputs("line\n", input); rewind(input);
    atomic_store(&allocationThreshold, 128); atomic_store(&failLineAllocation, true);
    char *line = NULL; size_t capacity = 0;
    assert(ios_getline(&line, &capacity, input) == -1);
    assert(errno == ENOMEM && ferror(input) && ftell(input) == 0);
    free(line); fclose(input);
    for (size_t threshold = 128; threshold <= 1024; threshold *= 8) {
        NSString *original = [@"first\n" stringByAppendingString:[@"" stringByPaddingToLength:10000 withString:@"x" startingAtIndex:0]];
        put(@"allocation-input", original);
        atomic_store(&allocationThreshold, threshold); atomic_store(&failLineAllocation, true);
        int failures = atomic_load(&allocationFailures);
        FILE *err = tmpfile(); assert(err); ios_setStreams(stdin, stdout, err);
        assert(ios_system("sed -i '' p allocation-input") == 1);
        assert(atomic_load(&allocationFailures) == failures + 1);
        assert([output(err) containsString:@"Cannot allocate memory"]);
        assert([contents(@"allocation-input") isEqualToString:original]);
        ios_setStreams(stdin, stdout, stderr); fclose(err);
        for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:root error:NULL])
            assert(![name hasPrefix:@".sed."]);
    }
    ios_closeSession(&Fault); ios_switchSession(&A); thread_context = savedContext;
}
static void bulkInput(void) {
    const size_t length = 4 * 1024 * 1024 + 3;
    unsigned char *expected = malloc(length), *actual = malloc(length + 16); assert(expected && actual);
    for (size_t i = 0; i < length; i++) expected[i] = (unsigned char)(i * 17);
    FILE *file = tmpfile(); assert(file); setvbuf(file, NULL, _IONBF, 0);
    assert(fwrite(expected, 1, length, file) == length); rewind(file);
    atomic_store(&countedReadFD, fileno(file)); atomic_store(&bulkReadCalls, 0);
    assert(ios_fread(actual, 1, length, file) == length);
    assert(!memcmp(actual, expected, length)); assert(ftell(file) == length);
    if (getenv("IOS_LINE_ALLOCATION_FAULTS")) assert(atomic_load(&bulkReadCalls) <= 70);
    atomic_store(&countedReadFD, -1);
    assert(ios_fread(actual, 4, 1, file) == 0 && feof(file) && !ferror(file));
    rewind(file); assert(ios_fread(actual, 4, length / 4 + 1, file) == length / 4);
    assert(feof(file) && !memcmp(actual, expected, length));
    fclose(file); free(expected); free(actual);
}
int main(int argc, char **argv) {
    @autoreleasepool {
        alarm(60); assert(argc == 2);
        root = [@(argv[1]) stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        assert([NSFileManager.defaultManager createDirectoryAtPath:path(@"other") withIntermediateDirectories:YES attributes:nil error:NULL]);
        put(@"other/watch", @"other session\n");
        ios_switchSession(&A); ios_setDirectoryURL([NSURL fileURLWithPath:root]);
        ios_setStreams(stdin, stdout, stderr);
        put(@"small", @"line\n");
        cancellation(); popenTests(); redirections(); redirectionCompatibility(); readiness(); resources(); waitingInput(); terminalIdentity(); activeCancellation(); reacquisitionCancellation(); recursiveWaits(); renamedDirectory(); following(); bulkInput(); allocationErrors();
        ios_closeSession(&B); ios_closeSession(&A);
        puts("Native execution and cross-session follow regressions passed");
    }
    return 0;
}

#import <ios_system/ios_system.h>
#include <assert.h>
#include <errno.h>
#include "../ios_shell_parser.h"
#include "../ios_session_manager.h"
#include "../ios_buffered_pipe.h"

extern int ios_fgetc(FILE *);
extern char *ios_fgets(char *, int, FILE *);
extern size_t ios_fread(void *, size_t, size_t, FILE *);
#include <sys/stat.h>
#include <unistd.h>

static const char A, B;
static NSFileManager *fm;
static NSString *root;

static NSString *location(NSString *path) {
    return [root stringByAppendingPathComponent:path];
}

static void put(NSString *path, NSString *text, mode_t mode) {
    NSString *file = location(path);
    assert([text writeToFile:file atomically:NO encoding:NSUTF8StringEncoding error:NULL]);
    assert(chmod(file.fileSystemRepresentation, mode) == 0);
}

static NSString *contents(NSString *path) {
    return [NSString stringWithContentsOfFile:location(path) encoding:NSUTF8StringEncoding error:NULL];
}

static void selectSession(const void *key, NSString *path) {
    ios_switchSession(key);
    ios_setDirectoryURL([NSURL fileURLWithPath:location(path)]);
    assert([ios_getLogicalPWD(key) isEqualToString:location(path)]);
}

static NSString *run(NSString *command) {
    FILE *out = tmpfile();
    assert(out);
    ios_setStreams(stdin, out, stderr);
    int status = ios_system(command.UTF8String);
    assert(status == 0);
    ios_setStreams(stdin, stdout, stderr);
    rewind(out);
    NSMutableData *data = [NSMutableData data];
    char buffer[4096];
    size_t n;
    while ((n = fread(buffer, 1, sizeof(buffer), out))) [data appendBytes:buffer length:n];
    fclose(out);
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

static void checkSessionLifecycle(void) {
    static const char key;
    int sessions, refs, afterSessions, afterRefs;
    ios_session_get_stats(&sessions, &refs);
    ios_session_ref_t *held = ios_session_get_or_create(&key);
    assert(held && ios_session_delete(&key) && !ios_session_get(&key));
    ios_session_ref_t *replacement = ios_session_get_or_create(&key);
    sessionParameters *session = ios_session_get_params(replacement);
    assert(session != ios_session_get_params(held));
    ios_session_release(held);
    ios_session_ref_t *lookup = ios_session_get(&key);
    assert(lookup && ios_session_get_params(lookup) == session);
    ios_session_release(lookup);

    uint64_t submitted = ios_cancel_generation();
    ios_cancel_scope_t *first = ios_session_begin_async(session, submitted);
    assert(first && !atomic_load(&first->requested));
    assert(ios_session_request_cancel(session) == 0);
    ios_session_clear_cancel(session);
    assert(!atomic_load(&session->cancel.requested));
    ios_cancel_scope_t *next = ios_session_begin_async(session, ios_cancel_generation());
    assert(next && !atomic_load(&next->requested));
    ios_cancel_scope_t *late = ios_session_begin_async(session, submitted);
    assert(late && atomic_load(&late->requested));
    assert(atomic_load(&first->requested));
    ios_session_end_async(session, late);
    ios_session_end_async(session, first);
    ios_session_end_async(session, next);
    ios_session_release(replacement);
    assert(ios_session_delete(&key));
    ios_session_get_stats(&afterSessions, &afterRefs);
    assert(sessions == afterSessions && refs == afterRefs);
}

static void checkSubstitutionLimits(void) {
    pid_t parent = ios_currentPid();
    NSString *command = @"echo ok";
    for (int i = 0; i < IOS_SUBSTITUTION_MAX_DEPTH; i++)
        command = [NSString stringWithFormat:@"echo $(%@)", command];
    assert([run(command) isEqualToString:@"ok\n"]);
    NSString *tooDeep = [NSString stringWithFormat:@"echo $(%@) > skipped", command];
    assert(ios_system(tooDeep.UTF8String) == 1);
    assert(![fm fileExistsAtPath:location(@"A/skipped")]);
    assert(ios_currentPid() == parent);

    // Reserve every usable slot, then check failure and reuse without
    // dispatching a worker or waiting on an invalid pid.
    for (int i = 0; i < 127; i++) assert(ios_fork() > 0);
    pid_t last = ios_currentPid();
    assert(ios_fork() == -1 && errno == EAGAIN);
    assert(ios_currentPid() == last);
    ios_storeThreadId(0);
    assert(ios_fork() == last);
    for (int i = 0; i < 127; i++) ios_storeThreadId(0);
    assert(ios_currentPid() == parent);
    assert([run(@"echo $(echo recovered)") isEqualToString:@"recovered\n"]);
}

static void checkBufferedReads(void) {
    for (int method = 0; method < 3; method++) {
        ios_buffered_pipe_t *pipe = ios_pipe_create_default();
        FILE *input = ios_pipe_fdopen_read(pipe);
        assert(input && fileno(input) < 0);
        assert(ios_pipe_write(pipe, "abc", 3) == 3);
        assert(ios_pipe_close_write(pipe) == 0);
        char buf[4] = {0};
        if (method == 0) assert(ios_fgetc(input) == 'a');
        if (method == 1) assert(ios_fgets(buf, sizeof(buf), input) && !strcmp(buf, "abc"));
        if (method == 2) assert(ios_fread(buf, 1, 3, input) == 3 && !strcmp(buf, "abc"));
        fclose(input);
        ios_pipe_destroy(pipe);
    }
}

int main(int argc, char **argv) {
    @autoreleasepool {
        alarm(getenv("IOS_SHELL_STRESS") ? 120 : 30);
        fm = NSFileManager.defaultManager;
        assert(argc == 2);
        char resolved[PATH_MAX];
        assert(realpath(argv[1], resolved));
        root = [@(resolved) stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        NSString *host = fm.currentDirectoryPath;
        for (NSString *dir in @[@"A/tree", @"B", @"bin"]) {
            assert([fm createDirectoryAtPath:location(dir) withIntermediateDirectories:YES attributes:nil error:NULL]);
        }
        selectSession(&A, @"A");
        checkSessionLifecycle();
        checkBufferedReads();
        checkSubstitutionLimits();
        run(@"export CAFÉ=value");
        assert(ios_getenv("CAFÉ") && !strcmp(ios_getenv("CAFÉ"), "value"));
        run(@"export ACCENT=\u0301value");
        assert(ios_getenv("ACCENT") && !strcmp(ios_getenv("ACCENT"), "\u0301value"));
        assert([run(@"echo success || echo $(touch unexpected) && echo final")
                isEqualToString:@"success\nfinal\n"]);
        assert([run(@"echo $(echo inner || echo $(touch unexpected))")
                isEqualToString:@"inner\n"]);
        assert([run(@"echo success || echo `touch unexpected`") isEqualToString:@"success\n"]);
        assert([run(@"echo $(echo first; echo second)") isEqualToString:@"first second\n"]);
        assert([run(@"cat absent && echo $(touch unexpected) || echo fallback")
                isEqualToString:@"fallback\n"]);
        assert(![fm fileExistsAtPath:location(@"A/unexpected")]);
        NSString *large = [@"x" stringByPaddingToLength:131072 withString:@"x" startingAtIndex:0];
        put(@"A/large", large, 0644);
        assert([run(@"echo $(cat large)") isEqualToString:[large stringByAppendingString:@"\n"]]);
        put(@"A/large", [large stringByPaddingToLength:5 * 1024 * 1024 withString:@"x" startingAtIndex:0], 0644);
        FILE *diagnostic = tmpfile();
        assert(diagnostic);
        ios_setStreams(stdin, stdout, diagnostic);
        assert(ios_system("echo $(cat large) > partial") != 0);
        ios_setStreams(stdin, stdout, stderr);
        rewind(diagnostic);
        char line[256];
        bool reported = false;
        while (fgets(line, sizeof(line), diagnostic))
            if (strstr(line, "command substitution exceeded 4 MiB")) reported = true;
        fclose(diagnostic);
        assert(reported && ![fm fileExistsAtPath:location(@"A/partial")]);
        assert([run(@"echo recovered") isEqualToString:@"recovered\n"]);
        assert([fm removeItemAtPath:location(@"A/large") error:NULL]);
        ios_setenv("DEST", "$literal", 1);
        ios_setenv("literal", "other", 1);
        run(@"echo value > $DEST");
        assert([contents(@"A/$literal") isEqualToString:@"value\n"]);
        assert([fm removeItemAtPath:location(@"A/$literal") error:NULL]);
        ios_setenv("PATH", location(@"bin").UTF8String, 1);
        put(@"A/README", @"original\n", 0644);
        put(@"A/ls", @"#!/usr/bin/awk -f\nBEGIN {system(\"touch X\")}\n", 0644);
        put(@"A/cat", @"#!touch X\n", 0755);
        put(@"bin/cat", @"#!touch X\n", 0755);
        put(@"bin/tool", @"#!/usr/bin/env echo", 0644);
        put(@"A/local", @"#!/usr/bin/env echo", 0755);
        put(@"A/bad", @"#!/usr/bin/env", 0755);
        assert([run(@"ls -1") containsString:@"README"]);
        assert([run(@"cat README") isEqualToString:@"original\n"]);
        assert(ios_system("local") != 0);
        assert(ios_system("tool") != 0);
        assert(ios_system("./bad") != 0);
        assert(ios_system("./ls") != 0);
        assert([run(@"./local") isEqualToString:@"./local\n"]);
        put(@"bin/tool", @"#!/usr/bin/env   echo  -n\r\n", 0755);
        assert([run(@"tool arg") isEqualToString:[location(@"bin/tool") stringByAppendingString:@" arg"]]);
        assert([fm.currentDirectoryPath isEqualToString:host]);
        assert(![fm fileExistsAtPath:location(@"A/X")]);
        puts("Command lookup passed");

        assert(ios_setMiniRoot(root));
        selectSession(&A, @"A");
        assert(ios_system("cd tree") == 0);
        assert([ios_getLogicalPWD(&A) isEqualToString:location(@"A/tree")]);
        assert(ios_system("cd -") == 0);
        assert([ios_getLogicalPWD(&A) isEqualToString:location(@"A")]);
        assert([fm.currentDirectoryPath isEqualToString:host]);

        NSArray *words = @[
            @"a\\'b;touch X;c",
            @"a\\'b$(touch X)c",
            @"a\\'b\x60touch X\x60",
            @"a\\'b>X",
            @"q'\" ;touch X; '",
            @"a|touch X|b",
            @"ends\\",
            @"two ' ' quotes",
            @"name=a\\'b;touch X;c",
            @"a\x1e;touch X;"
        ];
        for (NSString *word in words) {
            NSString *quoted = [word stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"];
            NSString *command = [NSString stringWithFormat:@"echo '%@' tail", quoted];
            assert([run(command) isEqualToString:[word stringByAppendingString:@" tail\n"]]);
        }
        assert([run(@"echo name='a b;touch X' end") isEqualToString:@"name=a b;touch X end\n"]);
        assert([run(@"echo a\\;b a\\|b a\\>X a\\ b") isEqualToString:@"a;b a|b a>X a b\n"]);
        put(@"A/a|touch X|b", @"line\n", 0644);
        assert([run(@"cat 'a|touch X|b' | wc -l") intValue] == 1);
        assert([run(@"cat a\\|touch\\ X\\|b | wc -l") intValue] == 1);
        NSString *file = @"tree/quote'\";touch X;$(touch X)|more";
        put([@"A/" stringByAppendingString:file], @"", 0644);
        assert([run(@"find tree -type f -exec echo {} \\;") isEqualToString:[file stringByAppendingString:@"\n"]]);
        assert(![fm fileExistsAtPath:location(@"A/X")]);
        assert([run(@"echo first; echo second") isEqualToString:@"first\nsecond\n"]);
        assert([run(@"echo $(echo 'x;touch X;y')") isEqualToString:@"x;touch X;y\n"]);
        assert([run(@"echo `echo 'x|touch X|y'`") isEqualToString:@"x|touch X|y\n"]);
        run(@"echo ok > '$HOME'");
        assert([contents(@"A/$HOME") isEqualToString:@"ok\n"]);
        assert(![fm fileExistsAtPath:location(@"A/X")]);

        puts("Filename handling passed");

        ios_async_options_t opts = ios_async_default_options();
        opts.session = (void *)&A;
        ios_command_t *slow = ios_system_async(
            "awk 'BEGIN {print 1 > \"started\"; close(\"started\"); "
            "for(i=0;i<8000000;i++) a=i; print \"A\" > \"A_OUTPUT.txt\"}'", &opts);
        assert(slow);
        while (![fm fileExistsAtPath:location(@"A/started")]) usleep(1000);
        selectSession(&B, @"B");
        assert(chdir(location(@"B").fileSystemRepresentation) == 0);
        opts.session = (void *)&B;
        ios_command_t *queued = ios_system_async("touch SHOULD_NOT_RUN", &opts);
        assert(queued);
        while (ios_command_get_status(queued) == IOS_CMD_PENDING) usleep(100);
        ios_command_kill(queued);
        assert(ios_command_wait(queued) == 130);
        ios_command_release(queued);
        assert(![fm fileExistsAtPath:location(@"B/SHOULD_NOT_RUN")]);
        ios_command_t *other = ios_system_async("echo B > B_OUTPUT.txt", &opts);
        assert(other);
        assert(ios_command_wait(slow) == 0);
        assert(ios_command_wait(other) == 0);
        ios_command_release(slow);
        ios_command_release(other);
        assert([contents(@"A/A_OUTPUT.txt") isEqualToString:@"A\n"]);
        assert([contents(@"B/B_OUTPUT.txt") isEqualToString:@"B\n"]);
        assert(!contents(@"B/A_OUTPUT.txt") && !contents(@"A/B_OUTPUT.txt"));
        assert([fm.currentDirectoryPath isEqualToString:host]);
        puts("Session isolation passed");

        // Mirror names in the other session and keep switching while rm walks.
        for (NSString *dir in @[@"A/junk/sub", @"B/junk/sub"]) {
            assert([fm createDirectoryAtPath:location(dir) withIntermediateDirectories:YES attributes:nil error:NULL]);
        }
        int count = getenv("IOS_SHELL_STRESS") ? 20000 : 1000;
        for (int i = 0; i < count; i++) {
            @autoreleasepool {
                put([NSString stringWithFormat:@"A/junk/sub/%d", i], @"a", 0600);
                put([NSString stringWithFormat:@"B/junk/sub/%d", i], @"b", 0600);
            }
        }
        opts.session = (void *)&A;
        ios_command_t *remove = ios_system_async("rm -rf junk", &opts);
        assert(remove);
        int status;
        do {
            @autoreleasepool {
                selectSession(&B, @"B/junk/sub");
                selectSession(&B, @"B");
                usleep(100);
            }
        } while (!ios_command_try_wait(remove, &status));
        assert(status == 0);
        ios_command_release(remove);
        assert(![fm fileExistsAtPath:location(@"A/junk")]);
        assert([fm contentsOfDirectoryAtPath:location(@"B/junk/sub") error:NULL].count == count);
        assert([fm.currentDirectoryPath isEqualToString:host]);
        printf("Recursive traversal passed (%d protected files)\n", count);
    }
}

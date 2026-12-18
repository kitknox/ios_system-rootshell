#import <ios_system/ios_system.h>
#include <assert.h>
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

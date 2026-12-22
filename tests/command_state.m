#import <ios_system/ios_system.h>
#include <assert.h>
#include "../ios_session_manager.h"
#include <mach/mach.h>
#include <poll.h>
#include <signal.h>
#include <locale.h>
#include <fcntl.h>
#include <sys/utsname.h>
#include <sys/stat.h>
#include <unistd.h>

static const char A, B;
static NSString *root;

static NSString *path(NSString *name) {
    return [root stringByAppendingPathComponent:name];
}

static void put(NSString *name, NSString *text) {
    assert([text writeToFile:path(name) atomically:NO encoding:NSUTF8StringEncoding error:NULL]);
}

static NSString *readFile(NSString *name) {
    return [NSString stringWithContentsOfFile:path(name) encoding:NSUTF8StringEncoding error:NULL];
}

static void selectSession(const void *key) {
    ios_switchSession(key);
    ios_setDirectoryURL([NSURL fileURLWithPath:root]);
    assert([ios_getLogicalPWD(key) isEqualToString:root]);
}

static NSString *execute(NSString *command, BOOL success) {
    fprintf(stderr, "Testing %s\n", command.UTF8String);
    FILE *out = tmpfile();
    assert(out);
    ios_setStreams(stdin, out, stderr);
    int status = ios_system(command.UTF8String);
    ios_setStreams(stdin, stdout, stderr);
    assert((status == 0) == success);
    rewind(out);
    NSMutableData *data = [NSMutableData data];
    char buffer[8192];
    size_t n;
    while ((n = fread(buffer, 1, sizeof(buffer), out))) [data appendBytes:buffer length:n];
    assert(!ferror(out));
    fclose(out);
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

static NSString *run(NSString *command) {
    return execute(command, YES);
}

static void expect(NSString *cmd, NSString *expected) {
    NSString *actual = run(cmd);
    if (![actual isEqualToString:expected]) {
        fprintf(stderr, "%s returned %lu characters, expected %lu. First 100 characters were %.100s\n",
                cmd.UTF8String, actual.length, expected.length, actual.UTF8String);
        _Exit(1);
    }
}

static void dispatchTests(void) {
    put(@"data", @"x\n");
    NSMutableString *pipeline = [@"echo x" mutableCopy];
    for (int i = 1; i < 32; i++) [pipeline appendString:@" | cat"];
    expect(pipeline, @"x\n");
    [pipeline insertString:@"echo no > marker | " atIndex:0];
    execute(pipeline, NO);
    assert(![NSFileManager.defaultManager fileExistsAtPath:path(@"marker")]);
    NSString *alts = [@"" stringByPaddingToLength:100 withString:@"x|" startingAtIndex:0];
    expect([NSString stringWithFormat:@"grep -E '%@x' data | cat", alts], @"x\n");

    assert(!ios_popen("nosuchcmd", "r"));
    assert(!ios_popen("nosuchcmd", "w"));
    expect(@"awk 'BEGIN { \"nosuchcmd\" | getline x; print \"after\" }'", @"after\n");
    expect(@"echo $(echo nested)", @"nested\n");

    NSString *unicode = [@"" stringByPaddingToLength:200 withString:@"é" startingAtIndex:0];
    run([NSString stringWithFormat:@"alias zz='echo %@'", unicode]);
    expect(@"zz AAAA", [unicode stringByAppendingString:@" AAAA\n"]);
    selectSession(&B);
    expect(@"alias zz", @"");
    selectSession(&A);
    expect(@"zz", [unicode stringByAppendingString:@"\n"]);
    NSString *suffix = [@"" stringByPaddingToLength:200 withString:@"r" startingAtIndex:0];
    put([@"+1" stringByAppendingString:suffix], @"abc\n");
    execute(@"sort +1*", NO);
    execute([@"sort +1 -2" stringByAppendingString:suffix], NO);

    assert(fcntl(STDIN_FILENO, F_GETFD) >= 0);
    expect(@"cat data | diff - data", @"");
    assert(fcntl(STDIN_FILENO, F_GETFD) >= 0);
    expect(@"awk 'BEGIN { close(\"/dev/stdout\"); print \"open\" }'", @"open\n");
    FILE *in = tmpfile(), *out = tmpfile();
    assert(in && out);
    fputs("abc\n", in);
    ios_setStreams(in, out, stderr);
    for (NSString *cmd in @[@"cksum", @"sum"]) {
        rewind(in);
        assert(ios_system(cmd.UTF8String) == 0);
        assert(fcntl(fileno(in), F_GETFD) >= 0);
    }
    ios_setStreams(stdin, stdout, stderr);
    fclose(in);
    fclose(out);
    puts("Dispatch and stream ownership passed");
}

static void environmentTests(void) {
    assert(!getenv("IOS_TEST_SCOPE"));
    ios_setWindowSize(120, 41, &A);
    expect(@"printenv PWD", [root stringByAppendingString:@"\n"]);
    expect(@"printenv ROWS", @"41\n");
    expect(@"COLUMNS=17 printenv COLUMNS", @"17\n");
    assert(!strcmp(ios_getenv("COLUMNS"), "120"));
    assert(!ios_setenv("COLUMNS", "90", 1));
    assert(!strcmp(ios_getenv("COLUMNS"), "90"));
    assert([environmentAsArray() filteredArrayUsingPredicate:
        [NSPredicate predicateWithFormat:@"SELF BEGINSWITH 'PWD='"]].count == 1);
    assert(!ios_setenv("IOS_TEST_SCOPE", "hostA", 1));
    expect(@"IOS_TEST_SCOPE='one two' printenv IOS_TEST_SCOPE", @"one two\n");
    expect(@"printenv IOS_TEST_SCOPE", @"hostA\n");
    expect(@"IOS_TEST_SCOPE=first printenv IOS_TEST_SCOPE | cat", @"first\n");
    expect(@"IOS_TEST_SCOPE=first echo hi | printenv IOS_TEST_SCOPE", @"hostA\n");
    expect(@"IOS_TEST_SCOPE=temp echo once; printenv IOS_TEST_SCOPE", @"once\nhostA\n");
    expect(@"env -i", @"");
    expect(@"env -i IOS_TEST_SCOPE=new env", @"IOS_TEST_SCOPE=new\n");
    expect(@"env IOS_TEST_SCOPE=child printenv IOS_TEST_SCOPE", @"child\n");
    execute(@"env -u IOS_TEST_SCOPE printenv IOS_TEST_SCOPE", NO);
    expect(@"printenv IOS_TEST_SCOPE", @"hostA\n");
    run(@"export IOS_TEST_SCOPE='A value'");
    expect(@"printenv IOS_TEST_SCOPE", @"A value\n");
    selectSession(&B);
    assert(!ios_getenv("IOS_TEST_SCOPE"));
    run(@"setenv IOS_TEST_SCOPE B");
    expect(@"printenv IOS_TEST_SCOPE", @"B\n");
    selectSession(&A);
    expect(@"printenv IOS_TEST_SCOPE", @"A value\n");
    run(@"unsetenv IOS_TEST_SCOPE");
    assert(!ios_getenv("IOS_TEST_SCOPE") && !getenv("IOS_TEST_SCOPE"));
    NSString *saved = ios_getenv("PATH") ? @(ios_getenv("PATH")) : nil;
    run(@"unsetenv PATH");
    assert(!ios_getenv("PATH"));
    expect(@"echo still alive", @"still alive\n");
    if (saved) assert(!ios_setenv("PATH", saved.UTF8String, 1));
    selectSession(&B);
    expect(@"printenv IOS_TEST_SCOPE", @"B\n");
    selectSession(&A);
    puts("Environment isolation passed");
}

static void pathTests(void) {
    NSString *outside = [root stringByAppendingString:@"-other"];
    assert([NSFileManager.defaultManager createDirectoryAtPath:outside
        withIntermediateDirectories:NO attributes:nil error:NULL]);
    NSString *sample = [outside stringByAppendingPathComponent:@"outside"];
    assert([@"private" writeToFile:sample atomically:NO encoding:NSUTF8StringEncoding error:NULL]);
    NSString *relative = [NSString stringWithFormat:@"../%@/outside", outside.lastPathComponent];
    execute([@"cat " stringByAppendingString:relative], NO);
    execute([@"cat < " stringByAppendingString:relative], NO);
    execute([@"echo bad > " stringByAppendingString:relative], NO);
    assert(symlink(outside.fileSystemRepresentation, path(@"dirlink").fileSystemRepresentation) == 0);
    execute(@"cat dirlink/outside", NO);
    execute(@"echo bad > dirlink/new", NO);
    assert(![NSFileManager.defaultManager fileExistsAtPath:[outside stringByAppendingPathComponent:@"new"]]);
    assert(ios_setAllowedPaths(@[outside]));
    expect(@"cat dirlink/outside", @"private");
    ios_setAllowedPaths(@[]);
    expect(@"echo ok > allowed", @"");
    expect(@"cat < allowed", @"ok\n");
    puts("Checked opens passed");
}

static void argumentTests(void) {
    for (NSString *command in @[@"tail -n", @"tail -c", @"tail -b"]) {
        assert(ios_system(command.UTF8String) == 1);
    }
    expect(@"tail -n1 data", @"x\n");
    execute(@"cat data | tail -n 1152921504606846976", NO);
    execute(@"tail -n ' -2' data", NO);
    execute(@"tail -n -9223372036854775808 data", NO);
    execute(@"tail -b 9223372036854775807 data", NO);
    expect(@"tail -n -1 data", @"x\n");
    put(@"acl", [@"" stringByPaddingToLength:9000 withString:@"a" startingAtIndex:0]);
    put(@"target", @"unchanged\n");
    struct stat before, after;
    assert(!stat(path(@"target").fileSystemRepresentation, &before));
    execute(@"chmod -E target < acl", NO);
    assert(!stat(path(@"target").fileSystemRepresentation, &after));
    assert(before.st_mode == after.st_mode);
    execute(@"stat -f '%#+ -01111111111.1111111111Xd' data", NO);
    expect(@"stat -f '%z' data", @"2\n");
    put(@"pattern", @"one\ntwo\n\n");
    expect(@"sed -n '1{N;P;x;d;};P' pattern", @"one\n\n");
    expect(@"awk 'BEGIN {while ((getline line) > 0) {} print line}' data", @"x\n");
    execute(@"awk '/{2}/' data", NO);
    execute(@"awk '/(ab){1073741825}/' data", NO);
    expect(@"awk '/x{1,2}/' data", @"x\n");
    expect(@"awk '/x{0,3}/' data", @"x\n");
    expect(@"awk '/(unused){0}x/' data", @"x\n");
    expect(@"awk '/(x{1}){1}/' data", @"x\n");
    NSString *chars = [@"" stringByPaddingToLength:300 withString:@"x" startingAtIndex:0];
    expect([NSString stringWithFormat:@"awk '/[[:print:]%@]/' data", chars], @"x\n");
    for (int n = 20; n <= 86; n += 66) {
        NSString *stars = [@"" stringByPaddingToLength:n*2 withString:@"x*" startingAtIndex:0];
        expect([NSString stringWithFormat:@"awk '/%@/' data", stars], @"x\n");
    }
    expect(@"env -i -S -v", @"");
    expect(@"env -S 'echo split words' end", @"split words end\n");
    NSString *value = [@"" stringByPaddingToLength:512 withString:@"x" startingAtIndex:0];
    expect([NSString stringWithFormat:@"UNAME_MACHINE=%@ uname -m", value],
        [[value substringToIndex:sizeof(((struct utsname *)0)->machine)-1] stringByAppendingString:@"\n"]);

    // The product maps only whoami to id_main. Exercise the other modes
    // using a fixture command dictionary without changing the product list.
    NSDictionary *dict = @{@"id": @[@"shell.framework/shell", @"id_main", @"", @""]};
    assert([dict writeToFile:path(@"id.plist") atomically:YES]);
    assert(!addCommandList(path(@"id.plist")));
    assert([run(@"id") containsString:@"uid="]);
    assert(run(@"id -G").length > 1);
    assert([run(@"id -p") containsString:@"groups"]);
    NSMutableString *longDir = [NSMutableString string];
    while (longDir.length < PATH_MAX - 1) [longDir appendString:@"./"];
    [longDir deleteCharactersInRange:NSMakeRange(PATH_MAX - 1, 1)];
    execute([@"cp data " stringByAppendingString:longDir], NO);
    expect(@"cat data", @"x\n");
    puts("Argument limits passed");
}

static void signalTests(void) {
    const int signals[] = { SIGTERM, SIGHUP, SIGINT, SIGQUIT, SIGABRT, SIGBUS,
        SIGSEGV, SIGUSR1, SIGUSR2, SIGFPE, SIGPIPE, SIGINFO };
    enum { count = sizeof(signals) / sizeof(signals[0]) };
    struct sigaction before[count], after;
    for (int i = 0; i < count; ++i) assert(!sigaction(signals[i], NULL, &before[i]));
    expect(@"echo ok | tee -i | sort | awk '{print}'", @"ok\n");
    put(@"source", @"ok\n");
    expect(@"gzip -k source", @"");
    expect(@"cp source dest", @"");
    for (int i = 0; i < count; ++i) {
        assert(!sigaction(signals[i], NULL, &after));
        assert(before[i].sa_handler == after.sa_handler);
        assert(before[i].sa_flags == after.sa_flags);
        assert(before[i].sa_mask == after.sa_mask);
    }
    puts("Host signal dispositions passed");
}

static void consecutiveRuns(void) {
    NSString *first = @"f1 line1\nf1 line2\n";
    NSString *second = @"f2 KEEP ME line1\nf2 line2\n";
    put(@"f1", first);
    put(@"f2", second);
    expect(@"sed -i.bak q f1", @"");
    expect(@"sed -n p f2", second);
    assert([readFile(@"f2") isEqualToString:second]);
    assert([readFile(@"f1.bak") isEqualToString:first]);
    assert([readFile(@"f1") isEqualToString:@"f1 line1\n"]);

    put(@"secret", @"private\n");
    put(@"other", @"abc\n");
    expect(@"sed -n -E 's/(a)(b)/X/' other", @"");
    execute(@"sed -i.bak 's//x/' other", NO);
    assert([readFile(@"other") isEqualToString:@"abc\n"]);
    assert(![NSFileManager.defaultManager fileExistsAtPath:path(@"other.bak")]);
    expect(@"sed -n h secret", @"");
    selectSession(&B);
    expect(@"sed -n 'x;p;q' other", @"\n");
    for (int i = 0; i < 10; ++i) {
        expect(@"sed -n -e :a -e p other", @"abc\n");
        expect(@"sed -n -e :b -e p other", @"abc\n");
    }
    expect(@"cat other | tr '[=a=]' x", @"xbc\n");
    expect(@"cat other | tr a b", @"bbc\n");
    execute(@"awk 'BEGIN { print ( }'", NO);
    expect(@"awk 'BEGIN {print 42}'", @"42\n");
    struct sigaction before, after;
    assert(sigaction(SIGINT, NULL, &before) == 0);
    put(@"letters", @"b\na\n");
    expect(@"sort '--compress-program=touch SORT_MARKER;' other", @"abc\n");
    selectSession(&A);
    expect(@"sort -o letters letters", @"");
    assert(![NSFileManager.defaultManager fileExistsAtPath:path(@"SORT_MARKER")]);
    assert([readFile(@"letters") isEqualToString:@"a\nb\n"]);
    put(@"names", @"other\0");
    expect(@"sort --files0-from=names", @"abc\n");
    expect(@"sort letters", @"a\nb\n");
    expect(@"gzip -k -S .zz f1", @"");
    expect(@"gzip -k f2", @"");
    assert([NSFileManager.defaultManager fileExistsAtPath:path(@"f1.zz")]);
    expect(@"gzip -dc f2.gz", second);
    const unsigned char broken[] = {0x1f, 0x8b, 0x08, 0};
    assert([[NSData dataWithBytes:broken length:sizeof(broken)] writeToFile:path(@"broken.gz") atomically:NO]);
    execute(@"gzip -dk broken.gz", NO);
    assert(![NSFileManager.defaultManager fileExistsAtPath:path(@"broken")]);
    assert(sigaction(SIGINT, NULL, &after) == 0);
    assert(before.sa_handler == after.sa_handler);
    for (NSString *file in [NSFileManager.defaultManager contentsOfDirectoryAtPath:root error:NULL])
        assert(![file hasPrefix:@".sed."]);
    puts("Consecutive invocations passed");
}

static void pipelines(void) {
    NSString *big = [@"" stringByPaddingToLength:200000 * 10 withString:@"line ac 1\nline ac 2\n" startingAtIndex:0];
    put(@"big", big);
    NSString *changed = [big stringByReplacingOccurrencesOfString:@"ac" withString:@"bd"];
    NSString *words = [@"" stringByPaddingToLength:200000 * 5 withString:@"line\n" startingAtIndex:0];
    for (int i = 0; i < 5; ++i) {
        @autoreleasepool {
            expect(@"sed s/a/b/ big | sed s/c/d/", changed);
            expect(@"grep -C2 1 big | grep -B1 2", big);
            assert([run(@"wc -l big | wc -l") intValue] == 1);
            expect(@"awk '{print $1}' big | awk '{print $1}'", words);
        }
    }
    assert([run(@"wc -l big") intValue] == 200000);
    expect(@"cat big | tr a b | tr c d", changed);
    const char *locale = setlocale(LC_ALL, NULL);
    char *hostLocale = strdup(locale ?: "C");
    expect(@"sort -r letters | sort", @"a\nb\n");
    assert(!strcmp(setlocale(LC_ALL, NULL), hostLocale));
    free(hostLocale);
    // The app's usual TMPDIR is outside Documents. Spill and reopen all
    // runs inside the mini-root, and reject an explicit outside directory.
    expect(@"TMPDIR=.. sort -S 1M -u big", @"line ac 1\nline ac 2\n");
    execute(@"sort -T .. -S 1M -u big", NO);
    expect(@"sort -T . -S 1M -r big | sort -T . -S 1M -u", @"line ac 1\nline ac 2\n");
    for (NSString *file in [NSFileManager.defaultManager contentsOfDirectoryAtPath:root error:NULL])
        assert(![file hasPrefix:@".bsdsort."]);
    put(@"gaps", @"A\nM\nB\nC\nD\nE\nM\nF\n");
    expect(@"grep -C1 M gaps", @"A\nM\nB\n--\nE\nM\nF\n");
    expect(@"tail -n 10 big | tail -n 1", @"line ac 2\n");
    expect(@"cat big | tee copy1 | tr a b | tee copy2", [big stringByReplacingOccurrencesOfString:@"a" withString:@"b"]);
    assert([readFile(@"copy1") isEqualToString:big]);
    assert([readFile(@"copy2") isEqualToString:[big stringByReplacingOccurrencesOfString:@"a" withString:@"b"]]);
    assert([NSFileManager.defaultManager createDirectoryAtPath:path(@"tree/nested")
        withIntermediateDirectories:YES attributes:nil error:NULL]);
    put(@"tree/nested/deep", @"");
    put(@"tree/shallow", @"");
    expect(@"find tree -maxdepth 1 -type f -print > shallow | find tree -type f -print | sort",
           @"tree/nested/deep\ntree/shallow\n");
    assert([readFile(@"shallow") isEqualToString:@"tree/shallow\n"]);
    expect(@"ls -1 tree | ls -1 tree/nested", @"deep\n");
    expect(@"diff big copy1 | diff copy1 big", @"");
    assert(link(path(@"tree/shallow").fileSystemRepresentation,
                path(@"tree/alias").fileSystemRepresentation) == 0);
    NSString *usage = run(@"du -s tree");
    assert([usage containsString:@"tree"]);
    expect(@"du -s tree > sizes | du -s tree", usage);
    assert([readFile(@"sizes") isEqualToString:usage]);
    expect(@"gzip -k -S .one copy1 | gzip -k -S .two copy2", @"");
    expect(@"gzip -dc -S .one copy1.one", big);
    expect(@"gzip -dc -S .two copy2.two", readFile(@"copy2"));
    puts("Overlapping pipeline stages passed");
}

static void copies(void) {
    // Exceed cp's 8 MiB mmap threshold to exercise the read/write buffer.
    for (NSString *name in @[@"a", @"b"]) {
        NSString *data = [@"" stringByPaddingToLength:32 * 1024 * 1024 withString:name startingAtIndex:0];
        put(name, data);
    }
    expect(@"cp a aa | cp b bb", @"");
    assert([NSFileManager.defaultManager contentsEqualAtPath:path(@"a") andPath:path(@"aa")]);
    assert([NSFileManager.defaultManager contentsEqualAtPath:path(@"b") andPath:path(@"bb")]);
    puts("Concurrent copies passed");
}

static int openDescriptors(void) {
    int count = 0;
    for (int fd = 0; fd < 4096; ++fd)
        if (fcntl(fd, F_GETFD) >= 0) ++count;
    return count;
}

static size_t residentBytes(void) {
    mach_task_basic_info_data_t info;
    mach_msg_type_number_t count = MACH_TASK_BASIC_INFO_COUNT;
    assert(task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info, &count) == KERN_SUCCESS);
    return info.resident_size;
}

static void resourceTests(void) {
    put(@"lines", @"first\nlast\nlast\n");
    put(@"empty", @"");
    expect(@"uniq empty", @"");
    expect(@"tail -n 1 lines", @"last\n");
    expect(@"uniq lines", @"first\nlast\n");
    expect(@"uniq lines dedup", @"");
    assert([readFile(@"dedup") isEqualToString:@"first\nlast\n"]);
    expect(@"find lines -exec echo {} + -quit", @"lines\n");
    expect(@"find lines -regex 'lines' -exec echo {} \\;", @"lines\n");
    const char *commands[] = {
        "find lines", "find lines -exec echo {} +", "tail -n 1 lines", "uniq lines"
    };
    FILE *sink = tmpfile();
    assert(sink);
    ios_setStreams(stdin, sink, stderr);
    for (int i = 0; i < 4; ++i) assert(ios_system(commands[i]) == 0);
    int before = openDescriptors();
    size_t initial = residentBytes();
    for (int round = 0; round < 200; ++round) {
        @autoreleasepool {
            for (int i = 0; i < 4; ++i) assert(ios_system(commands[i]) == 0);
        }
    }
    int after = openDescriptors();
    size_t final = residentBytes();
    ios_setStreams(stdin, stdout, stderr);
    fclose(sink);
    printf("200 rounds: %d -> %d descriptors, %.1f -> %.1f MiB resident\n",
           before, after, initial / 1048576., final / 1048576.);
    assert(before == after);
#if !__has_feature(address_sanitizer)
    assert(final < initial + 32 * 1024 * 1024);
#endif

    for (NSString *dir in @[@"old", @"new"]) {
        assert([NSFileManager.defaultManager createDirectoryAtPath:path(dir)
            withIntermediateDirectories:NO attributes:nil error:NULL]);
        for (int i = 0; i < 60; ++i)
            put([NSString stringWithFormat:@"%@/%d", dir, i], [dir stringByAppendingString:@"\n"]);
    }
    expect(@"chmod -R u+rw old", @"");
    NSString *diff = execute(@"diff -ru old new", NO);
    assert([diff componentsSeparatedByString:@"\n-old\n+new\n"].count == 61);
    NSMutableString *old = [NSMutableString string], *new = [NSMutableString string];
    for (int i = 0; i < 150; ++i) {
        [old appendFormat:@"old\nshared%d\n", i];
        [new appendFormat:@"new\nshared%d\n", i];
    }
    put(@"old/large", old);
    put(@"new/large", new);
    diff = execute(@"diff -u old/large new/large", NO);
    assert([diff componentsSeparatedByString:@"\n-old\n+new\n"].count == 151);
    puts("Recursive and large unified diffs passed");
}

static void dateTests(void) {
    NSString *saved = getenv("TZ") ? @(getenv("TZ")) : nil;
    execute(@"date -u -r 99999999999999999", NO);
    assert(saved ? getenv("TZ") && [saved isEqualToString:@(getenv("TZ"))] : !getenv("TZ"));
    expect(@"date -u -r 0 '+%F %T %Z %z %s'", @"1970-01-01 00:00:00 UTC +0000 0\n");
    expect(@"TZ=UTC-5:30 date -r 0 '+%T %z %s'", @"05:30:00 +0530 0\n");
    expect(@"TZ=America/New_York date -r 0 '+%F %T %z %s'", @"1969-12-31 19:00:00 -0500 0\n");
    expect(@"TZ=America/New_York date -r 0 -v+6m '+%F %T %z'", @"1970-06-30 19:00:00 -0400\n");
    expect(@"TZ=America/New_York date -u -r 0 -v+1d '+%T %s'", @"00:00:00 86400\n");
    for (NSString *base in @[@"1704067200", @"1719792000"]) {
        NSString *cmd = [NSString stringWithFormat:
            @"TZ=America/New_York date -j -r %@ -f '%%F %%T' '2024-03-10 02:30:00' '+%%F %%T %%z'", base];
        expect(cmd, @"2024-03-10 03:30:00 -0400\n");
    }
    expect(@"TZ=America/New_York date -j -r 0 -f '%F %T' '2024-11-03 01:30:00' '+%T %z'",
           @"01:30:00 -0400\n");
    expect(@"date -ju -r 0 -f %F 2001-01-01 +%F", @"2001-01-01\n");
    assert(saved ? getenv("TZ") && [saved isEqualToString:@(getenv("TZ"))] : !getenv("TZ"));
    puts("Command-local time zones passed");
}

static dispatch_semaphore_t started, resumeWorker, finished;
static int pendingRuns;

static int testCommand(int argc, char **argv) {
    assert(argc >= 2);
    if (!strcmp(argv[1], "cancel")) {
        assert(ios_kill() == 0);
    } else if (!strcmp(argv[1], "pending")) {
        ++pendingRuns;
    } else {
        struct pollfd wake = { .fd = ios_sessionCancelFD(), .events = POLLIN };
        assert(wake.fd >= 0);
        dispatch_semaphore_signal(started);
        assert(dispatch_semaphore_wait(resumeWorker, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0);
        assert(ios_sessionCancelRequested());
        assert(poll(&wake, 1, 0) == 1 && (wake.revents & POLLIN));
        fprintf(thread_stdout, "worker finished\n");
    }
    return 0;
}

static void completion(ios_command_t *cmd, int code, void *data) {
    assert(ios_command_get_status(cmd) == IOS_CMD_TIMEOUT && code == -1);
    dispatch_semaphore_signal(finished);
}

static void startupCancellationTest(NSString *work) {
    // The fixture cancels from its initializer, after curl has reserved its
    // process-wide slot but before the dispatcher starts a worker.
    NSString *library = [work stringByAppendingPathComponent:@"startup_cancel.dylib"];
    NSString *plist = path(@"startup.plist");
    NSDictionary *commands = @{@"curl": @[library, @"startup_test_main", @"", @"no"]};
    assert([commands writeToFile:plist atomically:YES]);
    assert(!addCommandList(plist));

    ios_session_ref_t *ref = ios_session_get(&A);
    assert(ref);
    sessionParameters *session = ios_session_get_params(ref);
    int depth = session->numCommand;
    int descriptors = openDescriptors();
    assert(ios_setenv("CANCEL_STARTUP", "1", 1) == 0);
    ios_async_options_t opts = ios_async_default_options();
    opts.session = (void *)&A;
    // ios_system_sync launches via ios_system_async and joins the handle.
    assert(ios_system_sync("curl > startup-output", &opts) == 130);
    assert(session->numCommand == depth && session->isMainThread);
    assert(openDescriptors() == descriptors);
    assert(ios_unsetenv("CANCEL_STARTUP") == 0);
    assert(ios_system_sync("curl > startup-output", &opts) == 0);
    assert([readFile(@"startup-output") isEqualToString:@"started\n"]);
    assert(session->numCommand == depth && session->isMainThread);
    assert(openDescriptors() == descriptors);
    ios_session_release(ref);
    puts("Command startup cancellation and immediate retry passed");
}

static void cancellationTests(void) {
    // Replace a known command in this test process to control the precise
    // point of cancellation, after one path was already queued for -exec +.
    registerCommandFunction(@"touch", testCommand);
    put(@"preserved", @"original");
    assert(ios_system("echo $(touch cancel) > preserved") == 130);
    assert([readFile(@"preserved") isEqualToString:@"original"]);
    assert(ios_system("touch cancel ; touch pending") == 130);
    assert(ios_system("touch cancel && touch pending") == 130);
    assert(ios_system("touch cancel || touch pending") == 130);
    assert(pendingRuns == 0);
    assert(ios_system("find lines -exec touch pending {} + -exec touch cancel \\;") == 130);
    assert(pendingRuns == 0);
    expect(@"find lines -exec touch pending {} +", @"");
    assert(pendingRuns == 1);

    started = dispatch_semaphore_create(0);
    resumeWorker = dispatch_semaphore_create(0);
    finished = dispatch_semaphore_create(0);
    ios_async_options_t opts = ios_async_default_options();
    opts.timeout_ms = 200;
    opts.session = (void *)&A;
    opts.callback = completion;
    opts.output = opts.error = tmpfile();
    assert(opts.output);
    uint64_t start = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    ios_command_t *cmd = ios_system_async("touch block", &opts);
    assert(cmd);
    assert(dispatch_semaphore_wait(started, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
    assert(ios_command_wait(cmd) == -1);
    uint64_t elapsed = clock_gettime_nsec_np(CLOCK_MONOTONIC) - start;
    assert(elapsed >= 200 * NSEC_PER_MSEC && elapsed < 2 * NSEC_PER_SEC);
    assert(ios_command_get_status(cmd) == IOS_CMD_TIMEOUT);
    assert(ios_command_wait(cmd) == -1);
    fclose(opts.output);
    // Queue a replacement while the timed-out worker still owns cwd. It must
    // wait for cleanup, preserving both the old cancellation flag and poll fd.
    ios_async_options_t nextOptions = ios_async_default_options();
    nextOptions.session = (void *)&A;
    nextOptions.output = tmpfile(); assert(nextOptions.output);
    ios_command_t *next = ios_system_async("echo overlapping", &nextOptions); assert(next);
    usleep(100000); assert(!ios_command_try_wait(next, NULL));
    dispatch_semaphore_signal(resumeWorker);
    assert(dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
    assert(ios_command_wait(next) == 0); ios_command_release(next);
    rewind(nextOptions.output);
    char line[32]; assert(fgets(line, sizeof(line), nextOptions.output));
    assert(strcmp(line, "overlapping\n") == 0); fclose(nextOptions.output);
    assert(ios_command_wait(cmd) == -1);
    ios_command_release(cmd);
    opts.output = opts.error = NULL;
    // Wait for the timed-out nested worker to actually unwind before
    // checking that its caller never opened the output redirection.
    cmd = ios_system_async("echo $(touch block) > preserved", &opts);
    assert(cmd);
    assert(dispatch_semaphore_wait(started, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
    assert(ios_command_wait(cmd) == -1);
    dispatch_semaphore_signal(resumeWorker);
    assert(dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
    ios_command_release(cmd);
    assert([readFile(@"preserved") isEqualToString:@"original"]);
    assert(ios_system_timeout("touch pending", &opts, 0) == -1);
    assert(dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
    assert(pendingRuns == 1);

    // A real command blocked in poll should wake up, close its input and
    // kqueue, and allow the next command in the same session to proceed.
    int before = openDescriptors();
    cmd = ios_system_async("tail -f -n 0 lines", &opts);
    assert(cmd);
    int code = 0;
    start = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    while (!ios_command_try_wait(cmd, &code)) {
        assert(clock_gettime_nsec_np(CLOCK_MONOTONIC) - start < 2 * NSEC_PER_SEC);
        usleep(1000);
    }
    assert(code == -1 && ios_command_get_status(cmd) == IOS_CMD_TIMEOUT);
    ios_command_release(cmd);
    assert(dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0);
    assert(openDescriptors() == before);
    opts.callback = NULL;
    assert(ios_system_timeout("uniq empty", &opts, 2000) == 0);
    expect(@"echo next", @"next\n");
    printf("Pending batch cancellation and timed wait passed (%.1f ms)\n", elapsed / 1e6);
}

static NSString *awkResult(NSString *program) {
    put(@"program.awk", program);
    return run(@"awk -f program.awk");
}

static void memorySafetyTests(void) {
    put(@"overlap", @"foobar\n");
    #define MARK(text) @"\33[01;31m\33[K" text @"\33[m\33[K"
    expect(@"grep --color=always -e foobar -e foo overlap", MARK(@"foobar") @"\n");
    expect(@"grep --color=always -e foo -e foobar overlap", MARK(@"foobar") @"\n");
    expect(@"grep --color=always -e bar -e foo overlap", MARK(@"foo") MARK(@"bar") @"\n");
    expect(@"grep -o -e bar -e oba -e foo overlap", @"foo\nbar\n");
    expect(@"grep -c -e foobar -e foo overlap", @"1\n");
    put(@"words", @"xfoo foo-bar foo\nxfoo\nfoo\n");
    expect(@"grep -ow -e foo -e bar words", @"foo\nbar\nfoo\nfoo\n");
    expect(@"grep -cw foo words", @"2\n");
    expect(@"grep -vw foo words", @"xfoo\n");
    expect(@"grep -x -e fo -e foo words", @"foo\n");
    expect(@"grep -v -e bar -e nothing words", @"xfoo\nfoo\n");
    put(@"accents", @"\u00e9foo foo\u00e9 foo\n");
    expect(@"grep -ow foo accents", @"foo\n");

    put(@"empties", @"xb\n");
    expect(@"grep -o -e 'a*' -e b empties", @"b\n");
    expect(@"grep -o 'b*' empties", @"b\n");
    expect(@"grep -o 'a*' empties", @"");
    expect(@"grep -o -e '' -e b empties", @"b\n");
    expect(@"grep -o -e b -e '' empties", @"b\n");
    expect(@"grep -c 'a*' empties", @"1\n");
    expect(@"grep -o '^b*' empties", @"");
    expect(@"grep 'a*' empties", @"xb\n");
    execute(@"grep -v 'a*' empties", NO);
    expect(@"grep --color=always -e 'a*' -e b empties", @"x" MARK(@"b") @"\n");
    put(@"repeat", @"xfoo-foo-foo\n\u00e9\u00e9a a\n");
    expect(@"grep -w foo-foo repeat", @"xfoo-foo-foo\n");
    expect(@"grep -ow foo-foo repeat", @"foo-foo\n");
    expect(@"grep -ow a repeat", @"a\n");
    expect(@"grep -o 'a*' repeat", @"a\na\n");
    execute(@"grep -w oo-foo-foo repeat", NO);
    // Neither empty matches nor rejected words may rescan the whole line.
    put(@"wide", [[@"" stringByPaddingToLength:200000 withString:@"x" startingAtIndex:0] stringByAppendingString:@" end\n"]);
    expect(@"grep -o -e 'a*' -e end wide", @"end\n");
    expect(@"grep -ow -e 'x*y' -e x -e end wide", @"end\n");

    for (int i = 0; i < 200; ++i) run(@"alias ll=ls -la");
    run(@"unalias ll");

    expect(@"awk 'BEGIN { for (i = 0; i < 390; i++) a[i] = i; for (k in a) { n++; for (j = 0; j < 390; j++) if (j != k) delete a[j] } print n, length(a) }'",
           @"1 1\n");
    expect(@"awk 'BEGIN { for (i = 0; i < 500; i++) a[i] = i; for (k in a) { n++; delete a[k] } print n, length(a) }'",
           @"500 0\n");
    expect(@"awk 'BEGIN { a[1]; a[2]; for (k in a) { delete a; n++ } print n }'", @"1\n");
    expect(@"awk 'BEGIN { a[1]; a[2]; for (k in a) { split(\"\", a); n++ } print n }'", @"1\n");
    expect(@"awk 'BEGIN { a[1]; for (k in a) for (i = 0; i < 500; i++) a[i]; print length(a) }'", @"500\n");
    expect(@"awk 'function f(a, k) { for (k in a) return k } BEGIN { a[7]; print f(a); for (k in a) break; print k }'",
           @"7\n7\n");
    expect(@"awk 'BEGIN { for (k in none) n++; print n + 0 }'", @"0\n");
    expect(@"awk -safe 'BEGIN { print 1 }'", @"1\n");
    expect(@"awk 'BEGIN { delete ARGV; delete ENVIRON; print 1 }'", @"1\n");
    expect(@"awk 'BEGIN { split(\"a b\", ARGV); split(\"c d\", ENVIRON); print ARGV[2] ENVIRON[1] }'", @"bc\n");
    execute(@"awk 'function f(p) { split(\"a b\", p); print p \"\" } BEGIN { f(x) }'", NO);
    execute(@"awk 'function f(p) { split(\"a b\", p); p = 1 } BEGIN { f() }'", NO);
    execute(@"awk 'function f(p) { split(\"a b\", p); return p + 1 } BEGIN { f(3) }'", NO);
    expect(@"awk 'function f(p) { split(\"a b\", p); return p[2] } BEGIN { print f(x), x[1] }'", @"b a\n");
    assert([awkResult(@"function f(n) { return n ? 1 + f(n - 1) : 0 }\nBEGIN { print f(1000) }\n") isEqualToString:@"1000\n"]);
    execute(@"awk 'function f(n) { if (n >= 0) { return 1 + f(n + 1) } } BEGIN { f(0) }'", NO);

    // The last line used to be followed by whatever the buffer held before.
    for (int extra = 0; extra < 3; ++extra) {
        NSMutableString *text = [NSMutableString string];
        while (text.length < 4090) [text appendString:@"abcdefghi\n"];
        [text appendString:[@"" stringByPaddingToLength:4096 * (extra + 1) - text.length withString:@"z" startingAtIndex:0]];
        put(@"exact", text);
        expect(@"sort exact", [text stringByAppendingString:@"\n"]);
        expect(@"sort -o exact exact", @"");
        assert([readFile(@"exact") isEqualToString:[text stringByAppendingString:@"\n"]]);
    }

    NSMutableString *set = [NSMutableString string];
    for (unichar ch = 0x4e00; ch < 0x9e00; ch += 2) [set appendFormat:@"%C", ch];
    put(@"cjk", @"a\u4e00b\u9dfec\n");
    expect([NSString stringWithFormat:@"cat cjk | tr -d %@", set], @"abc\n");
    expect([NSString stringWithFormat:@"cat cjk | tr %@ x", set], @"axbxc\n");

    for (NSString *top in @[@"deep1", @"deep2"]) {
        NSString *dir = [path(top) stringByAppendingString:[@"" stringByPaddingToLength:800 withString:@"/d" startingAtIndex:0]];
        assert([NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL]);
        assert([top writeToFile:[dir stringByAppendingPathComponent:@"f"] atomically:NO encoding:NSUTF8StringEncoding error:NULL]);
    }
    assert([execute(@"diff -r deep1 deep2", NO) containsString:@"-r deep1/d/"]);
    execute(@"diff --tabsize 4 overlap words", NO);
    expect(@"diff --tabsize 4 overlap overlap", @"");
    expect(@"diff --tabsize=4 overlap overlap", @"");
    execute(@"diff overlap overlap --tabsize", NO);
    puts("Memory safety regressions passed");
}

static void tailTests(void) {
    NSMutableString *text = [NSMutableString string], *reversed = [NSMutableString string];
    for (int i = 0; i < 60000; ++i) [text appendFormat:@"line %d\n", i];
    for (int i = 60000; i-- > 0;) [reversed appendFormat:@"line %d\n", i];
    put(@"log", text);
    expect(@"tail -r log", reversed);
    expect(@"tail -r -n 2 log", @"line 59999\nline 59998\n");
    expect(@"tail -r -c 7 log", @" 59999\n");
    NSString *longLine = [@"" stringByPaddingToLength:300000 withString:@"y" startingAtIndex:0];
    put(@"long", [NSString stringWithFormat:@"a\n%@\nb", longLine]);
    expect(@"tail -r long", [NSString stringWithFormat:@"b%@\na\n", longLine]);

    // Truncate the log while a full pipe holds tail in the middle of it.
    int fds[2];
    assert(!pipe(fds));
    FILE *out = fdopen(fds[1], "w");
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block int status = 0;
    [NSThread detachNewThreadWithBlock:^{
        ios_switchSession(&A);
        ios_setStreams(stdin, out, stderr);
        status = ios_system("tail -r log");
        ios_setStreams(stdin, stdout, stderr);
        fclose(out);
        dispatch_semaphore_signal(done);
    }];
    usleep(500000);
    assert(!truncate(path(@"log").fileSystemRepresentation, 0));
    char buffer[8192];
    while (read(fds[0], buffer, sizeof(buffer)) > 0) {}
    close(fds[0]);
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    assert(status == 1);
    puts("Reverse tail passed");
}

static void putBytes(NSString *name, const void *bytes, size_t length) {
    assert([[NSData dataWithBytes:bytes length:length] writeToFile:path(name) atomically:NO]);
}

static void staleValueTests(void) {
    put(@"arg1", @"one\n");
    expect(@"awk '{ ARGV[1] = \"changed value\"; delete ARGV[1]; print FILENAME }' arg1", @"arg1\n");
    expect(@"awk '{ FILENAME = \"x\"; print FILENAME }' arg1", @"x\n");
    NSString *change = @"function h() { s = \"a replacement long enough to need another block\"; return \"b\" }\n";
    #define CHANGE(body) [change stringByAppendingString:@"BEGIN { s = \"abc\" \"%s\"; " body @" }\n"]
    assert([awkResult(CHANGE(@"printf s, h()")) isEqualToString:@"abcb"]);
    assert([awkResult(CHANGE(@"print sprintf(s, h())")) isEqualToString:@"abcb\n"]);
    awkResult(CHANGE(@"print index(s, h())"));
    awkResult(CHANGE(@"print match(s, h())"));
    awkResult(CHANGE(@"print s ~ h()"));
    awkResult(CHANGE(@"print sub(/a/, h(), s)"));
    awkResult(CHANGE(@"print gsub(h(), \"x\", s)"));
    assert([awkResult(@"BEGIN { s = \"a\\\\\"; print (\"xa\\\\\" ~ s), (\"a\" ~ s) }\n") isEqualToString:@"1 0\n"]);
    execute(@"awk 'BEGIN { split(\"a\", SYMTAB) }'", NO);

    // Delete an element while an outer expression still holds it.
    #define DELETED(body) [@"function f() { delete a[1]; return \"b\" }\nBEGIN { a[1] = \"abc\"; " stringByAppendingString:body @" }\n"]
    #define EXPECT_DELETED(body, result) assert([awkResult(DELETED(body)) isEqualToString:result])
    EXPECT_DELETED(@"print index(a[1], f()), length(a)", @"2 0\n");
    EXPECT_DELETED(@"print match(a[1], f())", @"2\n");
    EXPECT_DELETED(@"print a[1] ~ f()", @"1\n");
    EXPECT_DELETED(@"print (a[1] < f())", @"1\n");
    EXPECT_DELETED(@"print a[1] f()", @"abcb\n");
    EXPECT_DELETED(@"print substr(a[1], 2, f() ? 1 : 0)", @"b\n");
    EXPECT_DELETED(@"print substr(\"xyz\", a[1] + 2, 1 + (f() == \"c\"))", @"y\n");
    EXPECT_DELETED(@"print sub(/b/, f(), a[1]), length(a)", @"1 0\n");
    EXPECT_DELETED(@"print gsub(f(), \"x\", a[1]), length(a)", @"1 0\n");
    EXPECT_DELETED(@"print sub(a[1], f(), $0)", @"0\n");
    EXPECT_DELETED(@"print atan2(a[1], f() == \"b\")", @"0\n");
    EXPECT_DELETED(@"b[f()] = a[1]; print b[\"b\"]", @"abc\n");
    EXPECT_DELETED(@"a[1] = f(); print a[1]", @"b\n");
    assert([awkResult(@"function g(p) { delete a; p = 1; return p }\nBEGIN { a[1] = 5; print g(a[1]), length(a) }\n") isEqualToString:@"1 0\n"]);
    assert([awkResult(@"function g(p) { p[1] = 1; return 5 }\nBEGIN { print g(\"a\" \"b\") }\n") isEqualToString:@"5\n"]);
    assert([awkResult(@"function g(p) { p[1] = 7 }\nBEGIN { g(x); print x[1] }\n") isEqualToString:@"7\n"]);
    puts("Values changed during evaluation passed");
}

static void malformedInputTests(void) {
    expect(@"echo 'a[b' | tr '[' '('", @"a(b\n");
    expect(@"echo 'a[b' | tr -d '['", @"ab\n");
    put(@"left", @"a\n");
    put(@"right", @"b\n");
    NSString *format = execute(@"diff '--changed-group-format=100%' left right", NO);
    assert([format hasPrefix:@"100%"]);

    // The first code must be a literal. 0x12c is not in the table yet.
    unsigned char crafted[300] = { 0x1f, 0x9d, 0x90, 0x2c, 0xff };
    memset(crafted + 5, 0xa5, sizeof(crafted) - 5);
    putBytes(@"bad.Z", crafted, sizeof(crafted));
    execute(@"uncompress bad.Z", NO);
    execute(@"gzip -dc bad.Z", NO);
    crafted[2] = 0xff;
    putBytes(@"bits.Z", crafted, sizeof(crafted));
    execute(@"uncompress bits.Z", NO);
    // A good start followed by an undefined code.
    const unsigned char late[] = { 0x1f, 0x9d, 0x90, 0x61, 0xc4, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff };
    putBytes(@"late.Z", late, sizeof(late));
    execute(@"uncompress late.Z", NO);
    NSMutableString *text = [NSMutableString string];
    for (int i = 0; i < 60000; ++i) [text appendFormat:@"line %d\n", i * 7919 % 60000];
    put(@"round", text);
    expect(@"compress round", @"");
    assert(!readFile(@"round"));
    expect(@"gzip -dc round.Z", text);
    expect(@"uncompress round.Z", @"");
    assert([readFile(@"round") isEqualToString:text]);

    // pack(1): 1 = a, 00 = b, 01 = end of file
    unsigned char packed[] = { 0x1f, 0x1e, 0, 0, 0, 3, 2, 1, 0, 'a', 'b', 0x94 };
    putBytes(@"good.z", packed, sizeof(packed));
    expect(@"gzip -dc good.z", @"aba");
    packed[5] = 9; // the end marker arrives early
    putBytes(@"early.z", packed, sizeof(packed));
    execute(@"gzip -dc early.z", NO);
    putBytes(@"short.z", packed, 5);
    execute(@"gzip -dc short.z", NO);
    packed[6] = 200;
    putBytes(@"depth.z", packed, sizeof(packed));
    execute(@"gzip -dc depth.z", NO);
    puts("Malformed input passed");
}

static void xargsTests(void) {
    put(@"items", @"one two three\n");
    expect(@"cat items | xargs echo", @"one two three\n");
    expect(@"cat items | xargs -n 1 echo", @"one\ntwo\nthree\n");
    expect(@"cat items | xargs -n 9223372036854775807 echo", @"one two three\n");
    for (NSString *n in @[@"-1", @"0", @"-9223372036854775808", @"x", @"5x"])
        execute([NSString stringWithFormat:@"cat items | xargs -n %@ echo", n], NO);
    expect(@"cat items | xargs -I {} echo a {} b", @"a one two three b\n");
    expect(@"cat items | xargs -J % echo a % b", @"a one two three b\n");
    expect(@"cat items | xargs -E two echo", @"one\n");
    expect(@"cat items | xargs -E tw echo", @"one two three\n");
    expect(@"cat items | xargs -s 12 echo", @"one\ntwo\nthree\n");
    execute(@"cat items | xargs nosuchcommand", NO);

    // The end marker used to be shared between concurrent invocations.
    dispatch_group_t group = dispatch_group_create();
    __block _Atomic int failures = 0;
    static char keys[4];
    for (int t = 0; t < 4; ++t) {
        dispatch_group_enter(group);
        [NSThread detachNewThreadWithBlock:^{
            ios_switchSession(&keys[t]);
            ios_setDirectoryURL([NSURL fileURLWithPath:root]);
            const char *command = t % 2 ? "cat items | xargs -E three echo" : "cat items | xargs -E two echo";
            const char *expected = t % 2 ? "one two\n" : "one\n";
            for (int i = 0; i < 100; ++i) {
                FILE *out = tmpfile();
                ios_setStreams(stdin, out, stderr);
                ios_system(command);
                ios_setStreams(stdin, stdout, stderr);
                rewind(out);
                char line[64] = "";
                if (!fgets(line, sizeof(line), out) || strcmp(line, expected)) ++failures;
                fclose(out);
            }
            dispatch_group_leave(group);
        }];
    }
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    assert(failures == 0);
    puts("xargs limits and concurrent end markers passed");
}

static void leakTests(void) {
    NSMutableString *text = [NSMutableString string];
    while (text.length < 8 << 20) [text appendString:@"some line of text\n"];
    put(@"text", text);
    // The header allocates the decoder. The first block is then invalid.
    putBytes(@"corrupt.bz2", "BZh9not a block header", 22);
    putBytes(@"corrupt.xz", "\xfd" "7zXZ\0not a stream header", 25);
    struct { const char *command; int rounds; } cases[] = {
        { "awk '{ print; exit }' text", 100 },
        { "awk '{ nosuch(1) }' text", 20 },
        { "awk '{ split(\"x\", a); a[1]++; exit 3 / 0 }' text", 100 },
        { "gzip -dc early.z", 100 },
        { "gzip -dc short.z", 100 },
        { "gzip -dc depth.z", 100 },
        { "awk 'BEGIN { for (i = 0; i < 50000; i++) a[i] = i; for (k in a) for (j in a) exit }'", 20 },
        { "awk 'BEGIN { for (i = 0; i < 50000; i++) a[i] = i; for (k in a) nosuch() }'", 10 },
        { "gzip -dc corrupt.xz", 30 },
        { "cat text | tail -r", 10 },
        { "awk 'BEGIN { for (i = 0; i < 50000; i++) a[i] = i }'", 20 },
        { "gzip -dc corrupt.bz2", 30 },
        { "cat items | xargs -n 1 echo", 50 },
        { "cat items | xargs -I {} echo {}", 50 },
    };
    FILE *sink = fopen("/dev/null", "w"), *savedErr = stderr;
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); ++i) {
        @autoreleasepool {
            ios_setStreams(stdin, sink, sink);
            for (int j = 0; j < 3; ++j) ios_system(cases[i].command);
            int fds = openDescriptors();
            size_t memory = residentBytes();
            for (int j = 0; j < cases[i].rounds; ++j) ios_system(cases[i].command);
            int fdsAfter = openDescriptors();
            size_t memoryAfter = residentBytes();
            ios_setStreams(stdin, stdout, savedErr);
            printf("%d x %s: %d -> %d descriptors, %.1f -> %.1f MiB\n", cases[i].rounds, cases[i].command,
                   fds, fdsAfter, memory / 1048576., memoryAfter / 1048576.);
            fflush(stdout);
            assert(fds == fdsAfter);
#if !__has_feature(address_sanitizer)
            assert(memoryAfter < memory + 24 * 1024 * 1024);
#endif
        }
    }
    fclose(sink);
    puts("Resources released after early exits and errors");
}

static void openTests(void) {
    // No scene exists here, so the presenting block finds no window.
    expect(@"open data", @"");
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];
    puts("Open without a window passed");
}

int main(int argc, char **argv) {
    @autoreleasepool {
        alarm(180);
        assert(argc == 2);
        char resolved[PATH_MAX];
        assert(realpath(argv[1], resolved));
        root = [@(resolved) stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        assert([NSFileManager.defaultManager createDirectoryAtPath:root
            withIntermediateDirectories:NO attributes:nil error:NULL]);
        selectSession(&A);
        assert(ios_setMiniRoot(root));
        signalTests();
        dispatchTests();
        argumentTests();
        environmentTests();
        pathTests();
        consecutiveRuns();
        pipelines();
        copies();
        resourceTests();
        dateTests();
        memorySafetyTests();
        tailTests();
        staleValueTests();
        malformedInputTests();
        xargsTests();
        leakTests();
        openTests();
        startupCancellationTest(@(resolved));
        cancellationTests();
    }
    return 0;
}

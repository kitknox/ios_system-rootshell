#import <ios_system/ios_system.h>
#include <assert.h>
#include <signal.h>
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
    expect(@"sort -r letters | sort", @"a\nb\n");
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

int main(int argc, char **argv) {
    @autoreleasepool {
        alarm(120);
        assert(argc == 2);
        char resolved[PATH_MAX];
        assert(realpath(argv[1], resolved));
        root = [@(resolved) stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        assert([NSFileManager.defaultManager createDirectoryAtPath:root
            withIntermediateDirectories:NO attributes:nil error:NULL]);
        selectSession(&A);
        assert(ios_setMiniRoot(root));
        consecutiveRuns();
        pipelines();
        copies();
    }
    return 0;
}

#pragma once

#import <Foundation/Foundation.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

// Read only enough to identify the interpreter. iOS can deny access(X_OK)
// even for scripts, so inspect the mode of the opened file directly.
static NSArray<NSString *> *ios_file_command(NSString *path, BOOL wasmOnly) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NONBLOCK);
    if (fd < 0) return nil;
    struct stat info;
    char bytes[4096];
    ssize_t length = -1;
    if (fstat(fd, &info) == 0 && S_ISREG(info.st_mode) &&
        (info.st_mode & (S_IXUSR | S_IXGRP | S_IXOTH))) {
        length = read(fd, bytes, sizeof(bytes));
    }
    close(fd);
    if (length <= 0) return nil;

    if (length >= 4 && memcmp(bytes, "\0asm", 4) == 0)
        return @[[path hasSuffix:@".wasm3"] ? @"wasm3" : @"wasm", path];
    if (wasmOnly) return nil;
    if ([path hasSuffix:@".bc"] || [path hasSuffix:@".ll"]) return @[@"lli", path];
    if ([path hasSuffix:@".wasm3"]) return @[@"wasm3", path];
    if ([path hasSuffix:@".wasm"]) return @[@"wasm", path];
    if (length < 3 || memcmp(bytes, "#!", 2) != 0) return nil;

    char *newline = memchr(bytes, '\n', length);
    if (newline) length = newline - bytes;
    if (length == sizeof(bytes) || memchr(bytes, 0, length)) return nil;
    NSString *line = [[NSString alloc] initWithBytes:bytes + 2 length:length - 2
                                          encoding:NSUTF8StringEncoding];
    NSCharacterSet *spaces = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    NSMutableArray<NSString *> *words = [NSMutableArray array];
    for (NSString *word in [line componentsSeparatedByCharactersInSet:spaces]) {
        if (word.length) [words addObject:word];
    }
    if ([words.firstObject.lastPathComponent isEqualToString:@"env"])
        [words removeObjectAtIndex:0];
    NSString *name = words.firstObject.lastPathComponent;
    if (!name.length || [name hasPrefix:@"-"] || [name containsString:@"/"]) return nil;
    if ([name isEqualToString:@"sh"]) name = @"dash";
    if ([name isEqualToString:@"node"]) name = @"jsc";
    words[0] = name;
    [words addObject:path];
    return words;
}

static NSArray<NSString *> *ios_search_path(NSString *name, NSString *path, BOOL wasmOnly) {
    NSArray *suffixes = wasmOnly ? @[@"", @".wasm3", @".wasm"]
                                 : @[@"", @".bc", @".ll", @".wasm3", @".wasm"];
    for (NSString *directory in [path componentsSeparatedByString:@":"]) {
        // Empty and relative entries would reintroduce implicit cwd lookup.
        if (![directory hasPrefix:@"/"]) continue;
        NSString *base = [directory stringByAppendingPathComponent:name];
        for (NSString *suffix in suffixes) {
            NSArray *command = ios_file_command([base stringByAppendingString:suffix], wasmOnly);
            if (command) return command;
        }
    }
    return nil;
}

// Return the argv prefix replacing argv[0], or nil to keep the original name.
static NSArray<NSString *> *ios_resolve_command(NSString *name, NSString *path, NSDictionary *commands) {
    if (!name.length) return nil;
    NSArray<NSString *> *prefix;
    if ([name containsString:@"/"]) {
        // Preserve conventional absolute spellings for bundled commands.
        NSString *directory = name.stringByDeletingLastPathComponent;
        if (([directory isEqualToString:@"/bin"] || [directory isEqualToString:@"/usr/bin"]) &&
            (commands[name.lastPathComponent] || [name.lastPathComponent isEqualToString:@"sh"]))
            return @[name.lastPathComponent];
        prefix = ios_file_command(name, NO);
    } else {
        if (commands[name] || [name isEqualToString:@"sh"]) return nil;
        prefix = ios_search_path(name, path, NO);
    }
    // A shebang may name a WASM interpreter installed in PATH.
    if (prefix && !commands[prefix.firstObject]) {
        NSArray *wasm = ios_search_path(prefix.firstObject, path, YES);
        if (wasm) return [wasm arrayByAddingObjectsFromArray:
                          [prefix subarrayWithRange:NSMakeRange(1, prefix.count - 1)]];
    }
    return prefix;
}

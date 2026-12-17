// Run with: xcrun clang -I. -pthread tests/getopt_thread_test.c getopt.c
//           getopt_long.c -o /tmp/getopt_thread_test && /tmp/getopt_thread_test
#include <assert.h>
#include <getopt.h>
#include <pthread.h>
#include <stdio.h>
#include "ios_error.h"

__thread FILE *thread_stderr;
extern __thread int __db_getopt_reset;

enum { thread_count = 8, iterations = 10000 };

static void *parse_options(void *unused) {
    (void)unused;
    thread_stderr = stderr;
    for (int i = 0; i < iterations; ++i) {
        char *argv[] = {"test", "-a", "alpha", "-b", "beta", NULL};
        __db_getopt_reset = 1;
        assert(getopt(5, argv, "a:b:") == 'a');
        assert(optarg != NULL && optarg[0] == 'a');
        assert(getopt(5, argv, "a:b:") == 'b');
        assert(optarg != NULL && optarg[0] == 'b');
        assert(getopt(5, argv, "a:b:") == -1);
        assert(optind == 5);

        char *long_argv[] = {"test", "--value=thread", NULL};
        struct option options[] = {{"value", required_argument, NULL, 'v'}, {NULL, 0, NULL, 0}};
        optind = optreset = 1;
        assert(getopt_long(2, long_argv, "", options, NULL) == 'v');
        assert(optarg != NULL && optarg[0] == 't');
        assert(getopt_long(2, long_argv, "", options, NULL) == -1);
    }
    return NULL;
}

int main(void) {
    pthread_t threads[thread_count];
    for (int i = 0; i < thread_count; ++i)
        assert(pthread_create(&threads[i], NULL, parse_options, NULL) == 0);
    for (int i = 0; i < thread_count; ++i)
        assert(pthread_join(threads[i], NULL) == 0);
    return 0;
}

// Regression-only allocation faults and read-call counting. The executable
// selects the affected streams, leaving the rest of the process untouched.
#include <errno.h>
#include <stdbool.h>
#include <stdlib.h>
#include <unistd.h>
extern bool ios_test_fail_line_allocation(size_t size);
extern void ios_test_record_read(int fd, size_t size);
static void *line_realloc(void *pointer, size_t size) {
    if (ios_test_fail_line_allocation(size)) {
        errno = ENOMEM;
        return NULL;
    }
    return realloc(pointer, size);
}
__attribute__((used, section("__DATA,__interpose")))
static const struct { const void *replacement, *original; } interpose_realloc = {
    (const void *)&line_realloc, (const void *)&realloc
};
static ssize_t counted_read(int fd, void *buffer, size_t size) {
    ios_test_record_read(fd, size);
    return read(fd, buffer, size);
}
__attribute__((used, section("__DATA,__interpose")))
static const struct { const void *replacement, *original; } interpose_read = {
    (const void *)&counted_read, (const void *)&read
};

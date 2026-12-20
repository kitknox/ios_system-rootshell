#import <ios_system/ios_system.h>
#include "../ios_session_manager.h"
#include <assert.h>

// Loaded instead of curl by the command-state suite. No network access.
__attribute__((constructor))
static void cancelDuringLoad(void) {
    if (!ios_getenv("CANCEL_STARTUP")) return;
    ios_session_ref_t *ref = ios_session_get(ios_getContext());
    assert(ref);
    assert(ios_session_request_cancel(ios_session_get_params(ref)) == 0);
    ios_session_release(ref);
}

int startup_test_main(int argc, char **argv) {
    fputs("started\n", ios_stdout());
    return 0;
}

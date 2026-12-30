#include "MediaGrabberPOSIX.h"
#include <errno.h>
#include <fcntl.h>

int mg_openat(int directory_fd, const char *name, int flags, mode_t mode)
{
    int fd = openat(directory_fd, name, flags, mode);
    // macOS can report ENOENT when two callers create the same file at once.
    // Reopen it so the loser reaches the lock instead of reporting a failure.
    for (int retries = 3; fd < 0 && errno == ENOENT && (flags & O_CREAT) && !(flags & O_EXCL) && retries > 0; retries--) {
        fd = openat(directory_fd, name, flags, mode);
    }
    return fd;
}

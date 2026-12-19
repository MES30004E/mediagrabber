#include "MediaGrabberPOSIX.h"
#include <fcntl.h>

int mg_openat(int directory_fd, const char *name, int flags, mode_t mode)
{
    return openat(directory_fd, name, flags, mode);
}

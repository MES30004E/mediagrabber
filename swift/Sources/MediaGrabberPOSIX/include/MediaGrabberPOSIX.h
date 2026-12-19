#ifndef MEDIAGRABBER_POSIX_H
#define MEDIAGRABBER_POSIX_H

#include <sys/types.h>

// Swift cannot call arbitrary C varargs. Keep openat descriptor-relative and
// always supply a mode, even when O_CREAT is not requested.
int mg_openat(int directory_fd, const char *name, int flags, mode_t mode);

#endif

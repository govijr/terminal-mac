#include "CPhoneShim.h"
#include <errno.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <unistd.h>

int tp_shm_create(const char *name, size_t size) {
    int fd = shm_open(name, O_CREAT | O_EXCL | O_RDWR, 0600);
    if (fd < 0) return -1;
    if (ftruncate(fd, (off_t)size) != 0) { close(fd); shm_unlink(name); return -1; }
    return fd;
}

int tp_shm_unlink(const char *name) { return shm_unlink(name); }

int tp_shm_exists(const char *name) {
    int fd = shm_open(name, O_RDONLY, 0);
    if (fd < 0) return errno == ENOENT ? 0 : 1;
    close(fd);
    return 1;
}

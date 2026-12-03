#define _GNU_SOURCE
#include <errno.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/syscall.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc != 2) return 64;
    char *end;
    errno = 0;
    long pid = strtol(argv[1], &end, 10);
    if (errno || *end || pid <= 0 || pid > INT_MAX) return 64;

    int fd = (int)syscall(SYS_pidfd_open, (pid_t)pid, 0);
    if (fd < 0) {
        perror("pidfd_open");
        return 74;
    }

    if (write(STDOUT_FILENO, "R", 1) != 1) return 74;

    char command;
    if (read(STDIN_FILENO, &command, 1) != 1 || command != 'T') return 64;

    struct pollfd target = {.fd = fd, .events = POLLIN};
    if (poll(&target, 1, 0) < 0) {
        perror("poll");
        return 74;
    }

    if (target.revents & (POLLIN | POLLHUP)) return 3;
    if (syscall(SYS_pidfd_send_signal, fd, SIGTERM, NULL, 0) == 0) return 0;
    if (errno == ESRCH) return 3;

    perror("pidfd_send_signal");
    return 74;
}

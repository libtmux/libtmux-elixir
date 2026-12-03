#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stddef.h>
#include <unistd.h>

static ssize_t read_retry(int fd, void *buffer, size_t size) {
    ssize_t count;
    do {
        count = read(fd, buffer, size);
    } while (count < 0 && errno == EINTR);
    return count;
}

static int credit(void) {
    const unsigned char expected[] = {0, 1, 'R'};
    for (size_t index = 0; index < sizeof expected; ++index) {
        unsigned char byte;
        ssize_t count = read_retry(STDIN_FILENO, &byte, 1);
        if (count <= 0) return (int)count;
        if (byte != expected[index]) return -1;
    }
    return 1;
}

static int write_all(const unsigned char *bytes, size_t size) {
    while (size) {
        ssize_t count = write(STDOUT_FILENO, bytes, size);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return -1;
        bytes += count;
        size -= (size_t)count;
    }
    return 0;
}

static int read_input(int input) {
    unsigned char frame[4096 + 2];
    struct pollfd watched[] = {
        {.fd = STDIN_FILENO, .events = POLLIN},
        {.fd = input, .events = POLLIN}
    };

    for (;;) {
        int result = poll(watched, 2, -1);
        if (result < 0 && errno == EINTR) continue;
        if (result < 0) return -1;
        if (watched[0].revents & (POLLHUP | POLLERR)) return 0;
        if (watched[0].revents & (POLLIN | POLLNVAL)) return -1;
        if (watched[1].revents & (POLLERR | POLLNVAL)) return -1;

        ssize_t count = read_retry(input, frame + 2, sizeof frame - 2);
        if (count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) continue;
        if (count <= 0) return (int)count;

        frame[0] = (unsigned char)(count >> 8);
        frame[1] = (unsigned char)count;
        return write_all(frame, (size_t)count + 2) == 0 ? 1 : -1;
    }
}

int main(int argc, char **argv) {
    if (argc != 2) return 64;

    int input = open(argv[1], O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    if (input < 0) return 74;

    int result;
    while ((result = credit()) == 1 && (result = read_input(input)) == 1) {}
    close(input);
    return result == 0 ? 0 : 74;
}

#define _POSIX_C_SOURCE 200809L
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static void selectors(int argc, char **argv) {
    for (int i = 1; i < argc; i++)
        puts(argv[i]);
    const char *names[] = {"TMUX", "TMUX_PANE"};
    for (size_t i = 0; i < 2; i++)
        fprintf(stderr, "%s=%s\n", names[i], getenv(names[i]) ? "set" : "unset");
}

static void environment(int argc, char **argv) {
    int printed = 0;
    for (int i = 2; i < argc; i++) {
        const char *value = getenv(argv[i]);
        if (value) {
            if (printed) putchar(0);
            printf("%s=%s", argv[i], value);
            printed = 1;
        }
    }
}

int main(int argc, char **argv) {
    if (argc < 2) return 64;
    if (strcmp(argv[1], "-N") == 0) {
        selectors(argc, argv);
    } else if (strcmp(argv[1], "env") == 0) {
        environment(argc, argv);
    } else if (strcmp(argv[1], "hold") == 0) {
        fputs("ready", stdout);
        fflush(stdout);
        for (;;) pause();
    } else if (strcmp(argv[1], "bytes") == 0) {
        const unsigned char bytes[] = {'o', 'u', 't', 0, 255};
        fwrite(bytes, 1, sizeof bytes, stdout);
        fputs("err", stderr);
        return 7;
    } else if (strcmp(argv[1], "flood") == 0) {
        if (argc == 3) {
            FILE *marker = fopen(argv[2], "w");
            if (!marker) return 74;
            struct timespec now;
            if (clock_gettime(CLOCK_MONOTONIC, &now) != 0) return 74;
            fprintf(marker, "%lld.%09ld\n", (long long)now.tv_sec, now.tv_nsec);
            if (fclose(marker) != 0) return 74;
            struct timespec delay = {.tv_sec = 1};
            while (nanosleep(&delay, &delay) != 0) {}
        }
        char bytes[8192];
        memset(bytes, 'x', sizeof bytes);
        while (fwrite(bytes, 1, sizeof bytes, stdout) == sizeof bytes) {}
    } else {
        return 64;
    }
    return 0;
}

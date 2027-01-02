#if defined(__linux__)
#define _GNU_SOURCE
#include <sys/prctl.h>
#elif defined(__APPLE__) || defined(__FreeBSD__) || defined(__OpenBSD__) || defined(__NetBSD__)
#if defined(__APPLE__)
#define _DARWIN_C_SOURCE
#else
#define _POSIX_C_SOURCE 200809L
#endif
#include <sys/resource.h>
#else
#error "unsupported platform for libtmux_io"
#endif
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define INPUT_MAX 32768
#define CHUNK_MAX 8192
#define OUT_SLOTS 8
#define OUT_MAX (CHUNK_MAX + 4)
#define ARGC_MAX 2048
#define ENVC_MAX 256

struct packet { unsigned char bytes[OUT_MAX]; size_t size, sent; };
struct state {
    unsigned char input[INPUT_MAX + 2], write[CHUNK_MAX];
    size_t input_have, input_need, write_size, write_sent;
    uint32_t write_id;
    int write_pending, write_failed, close_pending;
    struct packet output[OUT_SLOTS];
    unsigned head, count;
    int child_in, streams[2], exec_fd, signals[2];
    unsigned credits[2];
    int eof[2], configured, ready, parent_gone, stopping, reason;
    int retired, terminal, terminal_ack, fatal, fatal_errno, wait_status, leader_reaped;
    int cleanup_warned;
    pid_t child;
    int64_t deadline, cleanup_deadline, delivery_deadline;
};

static int signal_write = -1;
static volatile sig_atomic_t terminate_requested;

static int64_t now_ms(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t) == -1) _exit(120);
    return (int64_t)t.tv_sec * 1000 + t.tv_nsec / 1000000;
}

static void signal_event(int number) {
    int saved = errno;
    unsigned char byte = (unsigned char)number;
    if (number != SIGCHLD) terminate_requested = 1;
    if (signal_write != -1) { ssize_t result = write(signal_write, &byte, 1); (void)result; }
    errno = saved;
}

static uint16_t get16(const unsigned char *p) { return (uint16_t)((p[0] << 8) | p[1]); }
static uint32_t get32(const unsigned char *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
}
static void put32(unsigned char *p, uint32_t value) {
    p[0] = value >> 24; p[1] = value >> 16; p[2] = value >> 8; p[3] = value;
}
static void close_fd(int *fd) { if (*fd != -1) { close(*fd); *fd = -1; } }

static int enqueue(struct state *s, const unsigned char *body, size_t size) {
    if (s->terminal || s->count == OUT_SLOTS || size > OUT_MAX - 2) return 0;
    struct packet *p = &s->output[(s->head + s->count) % OUT_SLOTS];
    p->bytes[0] = size >> 8; p->bytes[1] = size;
    memcpy(p->bytes + 2, body, size);
    p->size = size + 2; p->sent = 0; s->count++;
    return 1;
}

static void stop_child(struct state *s, int reason) {
    if (s->terminal) return;
    if (!s->stopping) {
        s->stopping = 1; s->reason = reason; s->cleanup_deadline = now_ms() + 750;
        if (reason == 0 && !s->deadline) s->deadline = now_ms() + 750;
        /* Keep the leader unreaped until the group signal; its PID cannot be reused. */
        if (s->child > 0) (void)kill(-s->child, SIGKILL);
    } else if (reason != 0 && s->reason == 0) s->reason = reason;
    close_fd(&s->child_in);
    if (s->write_pending && s->write_sent != s->write_size) s->write_failed = 1;
    if (reason != 0 || s->parent_gone) {
        if (!s->delivery_deadline) s->delivery_deadline = now_ms() + 750;
        close_fd(&s->exec_fd);
        for (int i = 0; i < 2; i++) {
            close_fd(&s->streams[i]); s->eof[i] = 1; s->credits[i] = 0;
        }
    }
}

static void fail(struct state *s, int reason, int error) {
    if (!s->fatal) { s->fatal = reason; s->fatal_errno = error; }
    stop_child(s, 3);
}

static int nonblock(int fd) {
    int flags = fcntl(fd, F_GETFL);
    return flags == -1 ? -1 : fcntl(fd, F_SETFL, flags | O_NONBLOCK);
}

static void reset_child_signals(void) {
    sigset_t empty;
    sigemptyset(&empty);
    signal(SIGCHLD, SIG_DFL);
    signal(SIGTERM, SIG_DFL);
    signal(SIGHUP, SIG_DFL);
    signal(SIGINT, SIG_DFL);
    signal(SIGQUIT, SIG_DFL);
    signal(SIGPIPE, SIG_DFL);
    /* Last, so that a signal that waited takes its default action. */
    (void)sigprocmask(SIG_SETMASK, &empty, NULL);
}

static int create_pipe(int fds[2], int nonblocking, int pipe_size) {
#if defined(__linux__)
    int flags = O_CLOEXEC | (nonblocking ? O_NONBLOCK : 0);
    if (pipe2(fds, flags) == -1) return -1;
    if (pipe_size > 0 && fcntl(fds[0], F_SETPIPE_SZ, pipe_size) == -1) {
        int saved = errno;
        close_fd(&fds[0]); close_fd(&fds[1]);
        errno = saved;
        return -1;
    }
    return 0;
#else
    (void)pipe_size;
    if (pipe(fds) == -1) return -1;
    if (fcntl(fds[0], F_SETFD, FD_CLOEXEC) == -1 ||
        fcntl(fds[1], F_SETFD, FD_CLOEXEC) == -1 ||
        (nonblocking && (nonblock(fds[0]) == -1 || nonblock(fds[1]) == -1))) {
        int saved = errno;
        close_fd(&fds[0]); close_fd(&fds[1]);
        errno = saved;
        return -1;
    }
    return 0;
#endif
}

static int set_subreaper(void) {
#if defined(__linux__)
    return prctl(PR_SET_CHILD_SUBREAPER, 1);
#else
    return 0;
#endif
}

static int set_pdeathsig(void) {
#if defined(__linux__)
    return prctl(PR_SET_PDEATHSIG, SIGKILL);
#else
    return 0;
#endif
}

static int child_fds(int keep) {
#if defined(__linux__)
    DIR *directory = opendir("/proc/self/fd");
    if (!directory) return -1;
    int own = dirfd(directory);
    struct dirent *entry;
    while ((entry = readdir(directory)) != NULL) {
        char *end;
        long fd = strtol(entry->d_name, &end, 10);
        if (*end == '\0' && fd > 2 && fd != keep && fd != own) close((int)fd);
    }
    closedir(directory);
    return 0;
#else
    struct rlimit lim;
    long max_fd = getrlimit(RLIMIT_NOFILE, &lim) == 0 && lim.rlim_cur < 4096
        ? (long)lim.rlim_cur : 4096;
    for (int fd = 3; fd < (int)max_fd; fd++)
        if (fd != keep) close(fd);
    return 0;
#endif
}

static char *take_string(const unsigned char **at, size_t *left) {
    if (*left < 2) return NULL;
    size_t size = get16(*at); *at += 2; *left -= 2;
    if (size > *left || memchr(*at, 0, size)) return NULL;
    char *value = malloc(size + 1);
    if (!value) return NULL;
    memcpy(value, *at, size); value[size] = '\0'; *at += size; *left -= size;
    return value;
}

static void launch(struct state *s, const unsigned char *body, size_t size) {
    char *cwd = NULL, *args[ARGC_MAX + 1] = {0}, *environment[ENVC_MAX + 1] = {0};
    int pipes[4][2] = {{-1,-1},{-1,-1},{-1,-1},{-1,-1}};
    int error = EINVAL;
    if (size < 11 || body[0] != 'O' || body[1] != 3 || body[2] > 1) goto bad;
    int input_open = body[2];
    uint32_t timeout = get32(body + 3);
    if (timeout > 600000) goto bad;
    s->deadline = timeout ? now_ms() + timeout : 0;
    const unsigned char *at = body + 7;
    size_t left = size - 7;
    cwd = take_string(&at, &left);
    if (!cwd || !*cwd || left < 2) goto bad;
    unsigned count = get16(at); at += 2; left -= 2;
    if (!count || count > ARGC_MAX) goto bad;
    for (unsigned i = 0; i < count; i++) {
        args[i] = take_string(&at, &left);
        if (!args[i]) goto bad;
    }
    if (left < 2 || args[0][0] != '/') goto bad;
    unsigned env_count = get16(at); at += 2; left -= 2;
    if (env_count > ENVC_MAX) goto bad;
    for (unsigned i = 0; i < env_count; i++) {
        environment[i] = take_string(&at, &left);
        if (!environment[i]) goto bad;
        char *equals = strchr(environment[i], '=');
        if (!equals || equals == environment[i]) goto bad;
    }
    if (left) goto bad;
    for (int i = 0; i < 4; i++) {
        if (create_pipe(pipes[i], 0, 8192) == -1) { error = errno; goto bad; }
    }
    s->child = fork();
    if (s->child == -1) { s->child = 0; error = errno; goto bad; }
    if (s->child == 0) {
        int error_fd = pipes[3][1];
        if (setsid() == -1 || chdir(cwd) == -1 ||
            dup2(pipes[0][0], STDIN_FILENO) == -1 ||
            dup2(pipes[1][1], STDOUT_FILENO) == -1 ||
            dup2(pipes[2][1], STDERR_FILENO) == -1) goto exec_error;
        if (child_fds(error_fd) == -1) goto exec_error;
        reset_child_signals();
        execve(args[0], args, environment);
exec_error:
        error = errno;
        ssize_t result = write(error_fd, &error, sizeof error);
        (void)result;
        _exit(127);
    }
    close(pipes[0][0]); pipes[0][0] = -1;
    close(pipes[1][1]); pipes[1][1] = -1;
    close(pipes[2][1]); pipes[2][1] = -1;
    close(pipes[3][1]); pipes[3][1] = -1;
    s->child_in = pipes[0][1]; pipes[0][1] = -1;
    s->streams[0] = pipes[1][0]; pipes[1][0] = -1;
    s->streams[1] = pipes[2][0]; pipes[2][0] = -1;
    s->exec_fd = pipes[3][0]; pipes[3][0] = -1;
    if (!input_open) close_fd(&s->child_in);
    for (int i = 0; i < 2; i++) if (nonblock(s->streams[i]) == -1) goto launch_error;
    if (nonblock(s->exec_fd) == -1 ||
        (s->child_in != -1 && nonblock(s->child_in) == -1)) goto launch_error;
    s->configured = 1;
    goto out;
launch_error:
    error = errno;
bad:
    fail(s, 1, error);
out:
    free(cwd);
    for (unsigned i = 0; i < ARGC_MAX; i++) free(args[i]);
    for (unsigned i = 0; i < ENVC_MAX; i++) free(environment[i]);
    for (int i = 0; i < 4; i++) for (int j = 0; j < 2; j++) close_fd(&pipes[i][j]);
}

static void input_packet(struct state *s, const unsigned char *body, size_t size) {
    if (s->terminal) {
        if (size == 1 && body[0] == 'T') s->terminal_ack = 1;
        return;
    }
    /* A closing lane may still contain earlier credits or write fragments. */
    if (s->stopping && s->reason != 0) return;
    if (!s->configured && !s->stopping) { launch(s, body, size); return; }
    if (size == 1 && body[0] == 'Q') { stop_child(s, 1); return; }
    if (s->fatal || !s->ready) { fail(s, 1, EPROTO); return; }
    if (size == 4 && body[0] == 'R') {
        unsigned stream = body[1], credit = get16(body + 2);
        if (stream < 1 || stream > 2 || !credit || credit > CHUNK_MAX ||
            s->credits[stream - 1] || s->eof[stream - 1]) { fail(s, 1, EPROTO); return; }
        s->credits[stream - 1] = credit;
    } else if (size > 5 && size <= CHUNK_MAX + 5 && body[0] == 'W') {
        if (s->write_pending || (!s->stopping && s->child_in == -1)) { fail(s, 1, EPROTO); return; }
        s->write_id = get32(body + 1); s->write_size = size - 5; s->write_sent = 0;
        memcpy(s->write, body + 5, s->write_size); s->write_pending = 1; s->write_failed = s->stopping;
    } else if (size == 1 && body[0] == 'C') {
        if ((!s->stopping && s->child_in == -1) || s->write_pending || s->close_pending) { fail(s, 1, EPROTO); return; }
        close_fd(&s->child_in);
        s->close_pending = 1;
    } else fail(s, 1, EPROTO);
}

static void read_parent(struct state *s) {
    ssize_t count = read(STDIN_FILENO, s->input + s->input_have, s->input_need - s->input_have);
    if (count == 0) { s->parent_gone = 1; stop_child(s, 1); return; }
    if (count < 0) {
        if (errno != EINTR && errno != EAGAIN) { s->parent_gone = 1; stop_child(s, 1); }
        return;
    }
    s->input_have += (size_t)count;
    if (s->input_have != s->input_need) return;
    if (s->input_need == 2) {
        size_t size = get16(s->input);
        if (!size || size > INPUT_MAX) {
            fail(s, 1, EMSGSIZE);
            s->input_have = 0; s->input_need = 2;
            return;
        }
        s->input_need += size;
    } else {
        input_packet(s, s->input + 2, s->input_need - 2);
        s->input_have = 0; s->input_need = 2;
    }
}

static void write_parent(struct state *s) {
    if (!s->count) return;
    struct packet *p = &s->output[s->head];
    ssize_t size = write(STDOUT_FILENO, p->bytes + p->sent, p->size - p->sent);
    if (size > 0) {
        p->sent += (size_t)size;
        if (p->sent == p->size) { s->head = (s->head + 1) % OUT_SLOTS; s->count--; }
    } else if (size < 0 && errno != EINTR && errno != EAGAIN) {
        s->parent_gone = 1; stop_child(s, 1);
    }
}

static void read_stream(struct state *s, int index) {
    unsigned char body[CHUNK_MAX + 2];
    ssize_t size = read(s->streams[index], body + 2, s->credits[index]);
    if (size < 0) {
        if (errno != EINTR && errno != EAGAIN) fail(s, 3, errno);
        return;
    }
    body[1] = index + 1;
    if (size == 0) {
        body[0] = 'Z'; s->eof[index] = 1; close_fd(&s->streams[index]);
        (void)enqueue(s, body, 2);
    } else {
        body[0] = 'D'; (void)enqueue(s, body, (size_t)size + 2);
    }
    s->credits[index] = 0;
}

static void write_child(struct state *s) {
    ssize_t size = write(s->child_in, s->write + s->write_sent, s->write_size - s->write_sent);
    if (size > 0) s->write_sent += (size_t)size;
    else if (size < 0 && errno != EINTR && errno != EAGAIN) {
        s->write_failed = 1; close_fd(&s->child_in);
    }
}

static void kill_adopted(void) {
#if defined(__linux__)
    char path[80];
    snprintf(path, sizeof path, "/proc/self/task/%ld/children", (long)getpid());
    FILE *file = fopen(path, "re");
    if (!file) return;
    long child;
    /* Only unreaped direct children occur here; this process is their sole reaper. */
    for (unsigned count = 0; count < 4096 && fscanf(file, "%ld", &child) == 1; count++) {
        if (child > 0) (void)kill((pid_t)child, SIGKILL);
    }
    fclose(file);
#endif
}

static void lifecycle(struct state *s) {
    if (s->terminal) return;
    if (terminate_requested) stop_child(s, 1);
    if (s->deadline && now_ms() >= s->deadline) stop_child(s, 2);
    if (s->child > 0 && !s->stopping) {
        siginfo_t info = {0};
        if (waitid(P_PID, (id_t)s->child, &info, WEXITED | WNOHANG | WNOWAIT) == 0 && info.si_pid)
            stop_child(s, 0);
    }
    if (s->stopping) {
        kill_adopted();
        for (;;) {
            int status;
            pid_t child = waitpid(-1, &status, WNOHANG);
            if (child > 0) {
                if (child == s->child) {
                    s->leader_reaped = 1;
                    s->wait_status = WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
                }
                continue;
            }
            if (child == -1 && errno == ECHILD) s->retired = 1;
            break;
        }
    }
    if (s->write_pending && (s->write_sent == s->write_size || s->write_failed) && s->count < OUT_SLOTS) {
        unsigned char ack[8] = {'A'};
        put32(ack + 1, s->write_id);
        ack[5] = s->write_sent >> 8; ack[6] = s->write_sent; ack[7] = s->write_failed;
        (void)enqueue(s, ack, sizeof ack); s->write_pending = 0;
    }
    if (s->close_pending && s->count < OUT_SLOTS) {
        (void)enqueue(s, (const unsigned char *)"C", 1); s->close_pending = 0;
    }
    if (s->stopping && !s->retired && !s->cleanup_warned && now_ms() >= s->cleanup_deadline) {
        if (s->count < OUT_SLOTS) {
            unsigned char warning[] = {'F', 4, 0, 0, 0, 0};
            (void)enqueue(s, warning, sizeof warning); s->cleanup_warned = 1;
        }
    }
    if (s->retired && s->exec_fd == -1 && s->count < OUT_SLOTS &&
        (s->fatal || (s->eof[0] && s->eof[1] && !s->write_pending && !s->close_pending))) {
        unsigned char terminal[6];
        terminal[0] = s->fatal ? 'F' : 'E';
        terminal[1] = s->fatal ? s->fatal : s->reason;
        put32(terminal + 2, s->fatal ? (uint32_t)s->fatal_errno : (uint32_t)s->wait_status);
        if (!s->delivery_deadline) s->delivery_deadline = now_ms() + 750;
        (void)enqueue(s, terminal, sizeof terminal); s->terminal = 1;
    }
}

static void exec_result(struct state *s) {
    if (s->terminal || (s->stopping && s->reason != 0)) { close_fd(&s->exec_fd); return; }
    int error;
    ssize_t size = read(s->exec_fd, &error, sizeof error);
    if (size == 0) {
        unsigned char body[5] = {'S'};
        put32(body + 1, (uint32_t)s->child);
        if (!enqueue(s, body, sizeof body)) { fail(s, 1, ENOBUFS); return; }
        s->ready = 1; close_fd(&s->exec_fd);
    } else if (size > 0) { close_fd(&s->exec_fd); fail(s, 2, size == sizeof error ? error : EIO); }
    else if (errno != EINTR && errno != EAGAIN) { close_fd(&s->exec_fd); fail(s, 2, errno); }
}

static int connect_unix(const char *path, int flags) {
    struct sockaddr_un address = {.sun_family = AF_UNIX};
    if (strlen(path) >= sizeof address.sun_path) return -1;
    strcpy(address.sun_path, path);
#if defined(__linux__)
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC | flags, 0);
#else
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd != -1) {
        if (fcntl(fd, F_SETFD, FD_CLOEXEC) == -1 ||
            ((flags & O_NONBLOCK) && nonblock(fd) == -1)) {
            close(fd);
            return -1;
        }
    }
#endif
    if (fd == -1) return -1;
    if (connect(fd, (struct sockaddr *)&address, sizeof address) == -1) {
        close(fd); return -1;
    }
    return fd;
}

#if defined(__linux__)
static int control_number(const char *text, uint64_t *value) {
    if (*text < '0' || *text > '9') return -1;
    char *end;
    errno = 0;
    unsigned long long parsed = strtoull(text, &end, 10);
    if (errno || *end || parsed == 0 || parsed > UINT64_MAX) return -1;
    *value = parsed;
    return 0;
}

static int control_start_ticks(pid_t pid, uint64_t *ticks) {
    char path[64], stat_line[8192];
    snprintf(path, sizeof path, "/proc/%ld/stat", (long)pid);
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd == -1) return -1;
    ssize_t size = read(fd, stat_line, sizeof stat_line - 1);
    close(fd);
    if (size <= 0 || (size_t)size == sizeof stat_line - 1) return -1;
    stat_line[size] = '\0';

    /* Field 2 can contain spaces and closing parentheses. */
    char *field = strrchr(stat_line, ')');
    if (!field) return -1;
    for (int number = 3; number <= 22; number++) {
        field = strchr(field, ' ');
        if (!field) return -1;
        field++;
    }
    char *end = strchr(field, ' ');
    if (!end) return -1;
    *end = '\0';
    return control_number(field, ticks);
}
#endif

static int control_failure(const char *reason) {
    fprintf(stderr, "libtmux_io: %s\n", reason);
    return 122;
}

static int control_client(const char *pid, const char *start, const char *path, char **argv) {
#if defined(__linux__)
    uint64_t expected_pid, expected_ticks;
    if (control_number(pid, &expected_pid) == -1 || expected_pid > INT_MAX ||
        control_number(start, &expected_ticks) == -1 || path[0] != '/' ||
        argv[0][0] != '/' || strcmp(argv[1], "-N") != 0 ||
        strcmp(argv[2], "-S") != 0 || strcmp(argv[3], path) != 0)
        return control_failure("invalid borrowed control client arguments");

    /* Resolve the socket once. The pin survives exec and closes with the client. */
    int pin = open(path, O_PATH | O_CLOEXEC);
    struct stat info;
    if (pin == -1 || fstat(pin, &info) == -1 || !S_ISSOCK(info.st_mode))
        return control_failure("cannot pin borrowed socket");
    char pinned_path[64];
    snprintf(pinned_path, sizeof pinned_path, "/proc/self/fd/%d", pin);

    int peer_fd = connect_unix(pinned_path, SOCK_NONBLOCK);
    if (peer_fd == -1) return control_failure("cannot identify borrowed socket peer");
    struct ucred peer;
    socklen_t size = sizeof peer;
    int peer_result = getsockopt(peer_fd, SOL_SOCKET, SO_PEERCRED, &peer, &size);
    close(peer_fd);
    if (peer_result == -1 || size != sizeof peer || peer.pid <= 0)
        return control_failure("cannot identify borrowed socket peer");
    uint64_t ticks;
    if (peer.pid != (pid_t)expected_pid || control_start_ticks(peer.pid, &ticks) == -1 ||
        ticks != expected_ticks)
        return control_failure("borrowed socket peer changed");

    /* Socket activation can skip tmux's client connect even when -N is set. */
    if (unsetenv("LISTEN_PID") == -1 || fcntl(pin, F_SETFD, 0) == -1)
        return control_failure("cannot prepare borrowed control client");
    argv[3] = pinned_path;
    execv(argv[0], argv);
    return control_failure("cannot execute tmux client");
#else
    (void)pid; (void)start; (void)path; (void)argv;
    return control_failure("borrowed control pinning requires Linux O_PATH and SO_PEERCRED");
#endif
}

/* A tmux pane runs this launcher before it runs the application. The
 * connected owner releases the child and can cancel it without using keys.
 * The application's stdin, stdout and stderr remain the pane's PTY. */
static int program_command(int fd, int timeout) {
    struct pollfd input = {fd, POLLIN, 0};
    int ready = poll(&input, 1, timeout);
    if (ready == 0 || (ready < 0 && errno == EINTR)) return 0;
    unsigned char command;
    if (ready > 0 && read(fd, &command, 1) == 1) return command;
    return -1;
}

/* The owner sends the environment overrides on the private socket, so no
 * value enters a command line or the pane's start command. */
#define PROGRAM_ENV_MAX 16
#define PROGRAM_ENV_BYTES (PROGRAM_ENV_MAX * (128 + 1 + 1024 + 1))

static int program_read(int fd, void *buffer, size_t size, int64_t deadline) {
    size_t done = 0;
    while (done < size) {
        int64_t remaining = deadline - now_ms();
        if (remaining <= 0) return -1;
        struct pollfd input = {fd, POLLIN, 0};
        int ready = poll(&input, 1, (int)remaining);
        if (ready < 0 && errno != EINTR) return -1;
        if (ready <= 0) continue;
        ssize_t size_read = read(fd, (char *)buffer + done, size - done);
        if (size_read == 0 || (size_read < 0 && errno != EINTR && errno != EAGAIN)) return -1;
        if (size_read > 0) done += (size_t)size_read;
    }
    return 0;
}

/* `G`, a count, a big-endian byte length, then that many NAME=VALUE\0 entries. */
static int program_release(int fd, char *block, char **env, size_t *count) {
    int64_t deadline = now_ms() + 5000;
    unsigned char header[4];
    if (program_read(fd, header, sizeof header, deadline) == -1 || header[0] != 'G') return -1;
    size_t size = ((size_t)header[2] << 8) | header[3];
    *count = header[1];
    if (*count > PROGRAM_ENV_MAX || size > PROGRAM_ENV_BYTES) return -1;
    if (program_read(fd, block, size, deadline) == -1) return -1;
    char *entry = block, *end = block + size;
    for (size_t i = 0; i < *count; i++) {
        char *stop = memchr(entry, '\0', (size_t)(end - entry));
        char *equals = stop ? memchr(entry, '=', (size_t)(stop - entry)) : NULL;
        if (equals == NULL || equals == entry) return -1;
        env[i] = entry;
        entry = stop + 1;
    }
    return entry == end ? 0 : -1;
}

static void program_exec(char **argv, const char *cwd, char **env, size_t env_count,
                         pid_t supervisor, int exec_error, int released) {
    /* tmux starts a pane's process as leader of the foreground group. Do the
     * same, so that a program that signals its group does not reach the
     * launcher, and one that makes groups can pass the terminal on. Blocking
     * SIGTTOU lets a background group take the terminal. A key typed before
     * the supervisor is ready waits with the other signals. */
    int error = 0;
    char byte;
    sigset_t all;
    sigfillset(&all);
    (void)sigprocmask(SIG_BLOCK, &all, NULL);
    if (setpgid(0, 0) == -1) goto failed;
    (void)tcsetpgrp(STDIN_FILENO, getpid());
    if (write(exec_error, &error, sizeof error) != sizeof error) goto failed;
    while (read(released, &byte, 1) == -1 && errno == EINTR) {}
    reset_child_signals();
    if (set_pdeathsig() == -1) goto failed;
    if (getppid() != supervisor) _exit(122);
    if (child_fds(exec_error) == -1) goto failed;
    if (*cwd != '\0' && (chdir(cwd) == -1 || setenv("PWD", cwd, 1) == -1)) goto failed;
    for (size_t i = 0; i < env_count; i++) {
        char *equals = strchr(env[i], '=');
        if (equals == NULL) goto failed;
        *equals = '\0';
        if (setenv(env[i], equals + 1, 1) == -1) goto failed;
    }
    execv(argv[0], argv);
failed:
    error = errno;
    ssize_t result = write(exec_error, &error, sizeof error);
    (void)result;
    _exit(127);
}

static int program_interrupted(int socket_fd, int launcher_fd) {
    struct pollfd inputs[] = {
        {socket_fd, POLLIN, 0}, {launcher_fd, POLLIN, 0}, {STDIN_FILENO, 0, 0}
    };
    int ready = poll(inputs, 3, 10);
    if (ready == -1) return errno != EINTR;
    if (inputs[1].revents || inputs[2].revents) return 1;
    return inputs[0].revents && program_command(socket_fd, 0) != 0;
}

static int program_wait(pid_t child, int socket_fd, int launcher_fd, int *status) {
    int64_t lifetime = now_ms() + 120000, escalate = 0, abandon = 0;
    int command = 0;
    for (;;) {
        pid_t reaped = waitpid(child, status, WNOHANG | WUNTRACED);
        if (reaped == child) {
            if (!WIFSTOPPED(*status)) return 0;
            /* tmux resumes a stopped pane process, except after these two. */
            if (WSTOPSIG(*status) != SIGTTIN && WSTOPSIG(*status) != SIGTTOU &&
                kill(-child, SIGCONT) == -1)
                (void)kill(child, SIGCONT);
        }
        if (reaped < 0 && errno != EINTR) return -1;
        if (escalate == 0 && (command != 0 || now_ms() >= lifetime)) {
#if defined(__linux__)
            (void)kill(child, SIGTERM);
#else
            (void)kill(-child, SIGTERM);
#endif
            escalate = now_ms() + 250;
        } else if (escalate > 0 && abandon == 0 && now_ms() >= escalate) {
#if defined(__linux__)
            (void)kill(child, SIGKILL);
#else
            (void)kill(-child, SIGKILL);
#endif
            abandon = now_ms() + 750;
        } else if (abandon > 0 && now_ms() >= abandon) {
            return 1;
        }
        if (escalate != 0) (void)poll(NULL, 0, 10);
        else command = program_interrupted(socket_fd, launcher_fd);
    }
}

static int program_reap(void) {
    int64_t deadline = now_ms() + 750;
    do {
        kill_adopted();
        pid_t result;
        do { result = waitpid(-1, NULL, WNOHANG); } while (result > 0);
        if (result < 0 && errno == ECHILD) return 0;
        (void)poll(NULL, 0, 10);
    } while (now_ms() < deadline);
    return -1;
}

/* The child writes 0 once it leads the foreground group, then the errno of a
 * failure. A successful exec closes the pipe. */
static ssize_t program_report(int fd, int *value) {
    ssize_t size;
    do { size = read(fd, value, sizeof *value); } while (size < 0 && errno == EINTR);
    return size;
}

/* Waits for the first report, but not past the owner, the launcher, or five
 * seconds. */
static int program_reported(int fd, int socket_fd, int launcher_fd) {
    int64_t deadline = now_ms() + 5000;
    struct pollfd inputs[] = {
        {fd, POLLIN, 0}, {socket_fd, POLLIN, 0}, {launcher_fd, POLLIN, 0}
    };
    for (;;) {
        int64_t remaining = deadline - now_ms();
        if (remaining <= 0) return 0;
        int ready = poll(inputs, 3, (int)remaining);
        if (ready > 0) return inputs[0].revents != 0;
        if (ready < 0 && errno != EINTR) return 0;
    }
}

static int program_supervise(int fd, int launcher, const char *cwd,
                             char **env, size_t env_count, char **argv) {
    int report[2], release[2];
    if (set_subreaper() == -1 || create_pipe(report, 0, 0) == -1 ||
        create_pipe(release, 0, 0) == -1) {
        (void)dprintf(fd, "X %d\n", errno); return 122;
    }
    pid_t supervisor = getpid();
    pid_t child = fork();
    if (child < 0) {
        (void)dprintf(fd, "X %d\n", errno); return 122;
    }
    if (child == 0) {
        close(report[0]); close(release[1]);
        program_exec(argv, cwd, env, env_count, supervisor, report[1], release[0]);
    }
    close(report[1]); close(release[0]);
    /* With its parent in another session the program's group is orphaned, as in
     * a plain pane. The terminal's suspend key then does not stop it. */
    (void)setsid();
    int exec_error = 0;
    if (!program_reported(report[0], fd, launcher)) {
        (void)kill(child, SIGKILL);
        (void)program_reap();
        return 122;
    }
    ssize_t size = program_report(report[0], &exec_error);
    (void)dprintf(fd, "S %ld\n", (long)child);
    /* If the pane already hung up, never release the child into execv. */
    struct pollfd terminal = {STDIN_FILENO, 0, 0};
    if (poll(&terminal, 1, 0) > 0) {
        (void)kill(child, SIGKILL);
    } else {
        /* The program can end this process as soon as it runs. */
        close(release[1]);
        release[1] = -1;
    }

    int status;
    int waited = program_wait(child, fd, launcher, &status);
    if (release[1] != -1) close(release[1]);
    int retired = program_reap();
    if (waited != 0 || retired != 0) return 122;
    if (size == sizeof exec_error && exec_error == 0) size = program_report(report[0], &exec_error);
    if (size == sizeof exec_error) (void)dprintf(fd, "X %d\n", exec_error);
    else if (size != 0) return 122;
    else if (WIFEXITED(status)) (void)dprintf(fd, "E %d\n", WEXITSTATUS(status));
    else if (WIFSIGNALED(status)) (void)dprintf(fd, "K %d\n", WTERMSIG(status));
    else return 122;
    return 0;
}

/* tmux shows this status for a pane that is not the program's any more. A
 * respawn without a command runs the launcher again after its socket is gone.
 * tmux 3.8 keeps the status of the old launcher for a pane emptied with
 * `respawn-pane -k -E`, which took the terminal away. */
#define PROGRAM_PANE_LOST 121

static int program_exit(int status) {
    struct pollfd terminal = {STDIN_FILENO, 0, 0};
    return poll(&terminal, 1, 0) > 0 ? PROGRAM_PANE_LOST : status;
}

static int program_pane(const char *path, const char *cwd, char **argv) {
    static char block[PROGRAM_ENV_BYTES];
    char *env[PROGRAM_ENV_MAX];
    size_t env_count;
    signal(SIGINT, SIG_IGN); signal(SIGQUIT, SIG_IGN);
    signal(SIGHUP, SIG_IGN); signal(SIGPIPE, SIG_IGN);
    if (set_subreaper() == -1) return 122;
    int fd = connect_unix(path, 0);
    if (fd == -1) return PROGRAM_PANE_LOST;
    if (dprintf(fd, "R %ld\n", (long)getpid()) < 0 ||
        program_release(fd, block, env, &env_count) == -1)
        return 122;

    /* Keep the application subreaper alive if tmux loses its pane process. */
    int lifetime[2];
    if (create_pipe(lifetime, 0, 0) == -1) {
        (void)dprintf(fd, "X %d\n", errno); return 122;
    }
    pid_t supervisor = fork();
    if (supervisor == -1) {
        (void)dprintf(fd, "X %d\n", errno); return 122;
    }
    if (supervisor == 0) {
        close(lifetime[1]);
        return program_supervise(fd, lifetime[0], cwd, env, env_count, argv);
    }
    close(lifetime[0]);

    int status;
    pid_t result;
    do { result = waitpid(supervisor, &status, 0); } while (result == -1 && errno == EINTR);
    close(lifetime[1]);
    if (result == supervisor && WIFEXITED(status) && WEXITSTATUS(status) == 0)
        return program_exit(0);

    /* A lost supervisor can leave an exit status unknown even after its tree is gone. */
    (void)dprintf(fd, program_reap() == 0 ? "J\n" : "U\n");
    return program_exit(122);
}

int main(int argc, char **argv) {
    /* tmux treats one command argument as shell text; preserve singleton argv. */
    if (argc != 1) {
        if (strcmp(argv[1], "--control-client") == 0) {
            if (argc < 10) return control_failure("invalid borrowed control client arguments");
            return control_client(argv[2], argv[3], argv[4], argv + 5);
        }
        if (argc >= 5 && strcmp(argv[1], "--program-pane") == 0 && argv[4][0] == '/')
            return program_pane(argv[2], argv[3], argv + 4);
        if (argc == 3 && strcmp(argv[1], "--exec-one") == 0 && argv[2][0] &&
            strnlen(argv[2], 65536) < 65536)
            execvp(argv[2], argv + 2);
        _exit(1);
    }

    struct state s = {0};
    s.child_in = s.exec_fd = s.streams[0] = s.streams[1] = -1;
    s.input_need = 2; s.deadline = now_ms() + 750;
    if (set_subreaper() == -1 || create_pipe(s.signals, 1, 4096) == -1)
        return 122;
    signal_write = s.signals[1];
    struct sigaction action = {0};
    action.sa_handler = signal_event; sigemptyset(&action.sa_mask);
    sigaction(SIGCHLD, &action, NULL); sigaction(SIGTERM, &action, NULL);
    sigaction(SIGHUP, &action, NULL); sigaction(SIGINT, &action, NULL);
    signal(SIGPIPE, SIG_IGN);
    if (nonblock(STDIN_FILENO) == -1 || nonblock(STDOUT_FILENO) == -1) return 123;

    for (;;) {
        lifecycle(&s);
        if (s.parent_gone && s.retired) break;
        if (s.terminal && s.terminal_ack && s.count == 0) break;
        if (s.retired && s.delivery_deadline && now_ms() >= s.delivery_deadline) return 124;
        struct pollfd fds[7] = {
            {STDIN_FILENO, POLLIN, 0}, {STDOUT_FILENO, s.count ? POLLOUT : 0, 0},
            {s.signals[0], POLLIN, 0}, {s.terminal ? -1 : s.exec_fd, POLLIN, 0},
            {-1, POLLIN, 0}, {-1, POLLIN, 0}, {-1, POLLOUT, 0}
        };
        if (s.parent_gone) { fds[0].fd = fds[1].fd = -1; s.count = 0; }
        for (int i = 0; i < 2; i++)
            if (s.credits[i] && s.count < OUT_SLOTS) fds[4+i].fd = s.streams[i];
        if (s.write_pending && !s.write_failed && s.write_sent < s.write_size) fds[6].fd = s.child_in;
        int timeout = -1;
        int64_t deadline = s.terminal ? 0 : s.deadline;
        if (s.retired && s.delivery_deadline && (!deadline || s.delivery_deadline < deadline))
            deadline = s.delivery_deadline;
        if (s.stopping && !s.retired && !s.cleanup_warned &&
            (!deadline || s.cleanup_deadline < deadline)) deadline = s.cleanup_deadline;
        if (deadline) {
            int64_t remaining = deadline - now_ms();
            timeout = remaining <= 0 ? 0 : (int)remaining;
        }
        if (s.stopping && s.reason != 0) s.deadline = 0;
        int result = poll(fds, 7, timeout);
        if (result < 0) { if (errno != EINTR) fail(&s, 3, errno); continue; }
        if (fds[2].revents) {
            unsigned char bytes[128];
            while (read(s.signals[0], bytes, sizeof bytes) > 0) {}
        }
        if (fds[0].revents) read_parent(&s);
        if (fds[1].revents & (POLLERR | POLLHUP | POLLNVAL)) {
            s.parent_gone = 1; stop_child(&s, 1);
        } else if (fds[1].revents) write_parent(&s);
        if (fds[3].revents && s.exec_fd != -1) exec_result(&s);
        for (int i = 0; i < 2; i++)
            if (fds[4+i].revents && s.streams[i] != -1 && s.count < OUT_SLOTS) read_stream(&s, i);
        if (fds[6].revents && s.child_in != -1) write_child(&s);
    }
    return 0;
}

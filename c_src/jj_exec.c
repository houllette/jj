/* ExCmd offers one readable pipe. Label stdout and stderr on that pipe and
 * keep the process group under the lifetime of ExCmd's stdin. The reader
 * acknowledges a frame before the next one can be written. */
#define _POSIX_C_SOURCE 200809L
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdint.h>
#include <stdlib.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

static int64_t now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static int send_all(const void *data, size_t n) {
    const char *p = data;
    while (n) {
        ssize_t count = write(STDOUT_FILENO, p, n);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return -1;
        p += count;
        n -= count;
    }
    return 0;
}

static int frame(char tag, const void *data, size_t n) {
    uint32_t size = htonl(1 + n);
    return send_all(&size, 4) || send_all(&tag, 1) || send_all(data, n);
}

static int execute(pid_t *child, char **args, int out[2], int err[2]) {
    /* Some spawn implementations signal exec failures as an ordinary 127.
     * Classify known missing executables without guessing from that status. */
    if (access(args[0], X_OK)) return errno;
    /* The child starts in its own group. There is no parent/child race
     * between setting the group, exec, and an early cancellation. */
    posix_spawnattr_t attr;
    posix_spawn_file_actions_t files;
    if (posix_spawnattr_init(&attr) ||
        posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP) ||
        posix_spawnattr_setpgroup(&attr, 0) ||
        posix_spawn_file_actions_init(&files) ||
        posix_spawn_file_actions_addopen(&files, 0, "/dev/null", O_RDONLY, 0) ||
        posix_spawn_file_actions_adddup2(&files, out[1], 1) ||
        posix_spawn_file_actions_adddup2(&files, err[1], 2) ||
        posix_spawn_file_actions_addclose(&files, out[0]) ||
        posix_spawn_file_actions_addclose(&files, out[1]) ||
        posix_spawn_file_actions_addclose(&files, err[0]) ||
        posix_spawn_file_actions_addclose(&files, err[1])) return -1;
    int code = posix_spawn(child, args[0], &files, &attr, args, environ);
    posix_spawn_file_actions_destroy(&files);
    posix_spawnattr_destroy(&attr);
    return code;
}

/* Reading an acknowledgement or detecting pipe closure must always remain
 * possible, even if a grandchild inherited stdout or a consumer stalls. */
static int forward(int out, int err, int64_t deadline) {
    struct pollfd fds[] = {{0, POLLIN, 0}, {out, POLLIN, 0}, {err, POLLIN, 0}};
    int ack = 0, next = 1;
    while (fds[1].fd >= 0 || fds[2].fd >= 0 || ack) {
        int64_t remaining = deadline - now_ms();
        if (remaining <= 0) return 'T';
        int ready = poll(fds, ack ? 1 : 3, (int)remaining);
        if (ready < 0 && errno == EINTR) continue;
        if (!ready) return 'T';
        if (ready < 0) return -1;
        if (fds[0].revents) {
            char byte;
            if (!ack) return -1;
            ssize_t n = read(0, &byte, 1);
            if (n < 0 && errno == EINTR) continue;
            if (n != 1 || byte != 1) return -1;
            ack = 0;
            continue;
        }
        for (int j = 0; j < 2; j++) {
            int i = j ? 3 - next : next;
            if (!fds[i].revents) continue;
            char buf[16384];
            ssize_t n = read(fds[i].fd, buf, sizeof buf);
            if (n < 0 && errno == EINTR) continue;
            if (n < 0) return -1;
            if (n == 0) {
                close(fds[i].fd);
                fds[i].fd = -1;
            } else {
                if (frame(i == 1 ? 'O' : 'E', buf, (size_t)n)) return -1;
                ack = 1;
                next = 3 - i;
                break;
            }
        }
    }
    return 0;
}

int main(int argc, char **argv) {
    int out[2], err[2], status;
    if (argc < 3 || pipe(out) || pipe(err)) return 1;
    int64_t deadline = now_ms() + atoi(argv[1]);
    pid_t child;
    int code = execute(&child, argv + 2, out, err);
    if (code == ENOENT || code == ENOTDIR || code == EACCES || code == ENOEXEC)
        return frame('F', "", 0);
    if (code) return 1;

    signal(SIGPIPE, SIG_IGN);
    close(out[1]);
    close(err[1]);
    int result = forward(out[0], err[0], deadline);
    /* A process can close both streams well before exiting. Continue
     * monitoring the owner and deadline in that case. */
    while (!result) {
        siginfo_t info = {0};
        if (waitid(P_PID, child, &info, WEXITED | WNOHANG | WNOWAIT)) {
            if (errno == EINTR) continue;
            result = -1;
            break;
        }
        if (info.si_pid == child) break;
        struct pollfd owner = {0, POLLIN, 0};
        if (poll(&owner, 1, 2) > 0) result = -1;
        if (now_ms() >= deadline) result = 'T';
    }
    /* Keep the group leader waitable until after signaling its group, so
     * its numeric PID cannot be reused for an unrelated process. */
    kill(-child, SIGKILL);
    while (waitpid(child, &status, 0) < 0) if (errno != EINTR) return 1;
    if (result) return result < 0 || frame((char)result, "", 0);
    unsigned char exit_code = WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
    return frame('X', &exit_code, 1);
}

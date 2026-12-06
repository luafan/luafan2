/* Standalone regression companion; never linked into fan.so.
 * Build (Linux/macOS): cc -std=c11 -Wall -Wextra -Werror \
 *   tests/fixtures/popen_startup_test.c -o build/popen_startup_test
 * No Lua/libevent dependencies. The same helpers are included from popen.c;
 * only this translation unit substitutes syscalls, without a runtime backdoor.
 */
#define _GNU_SOURCE 1
#define _POSIX_C_SOURCE 200809L
/* Keep the standalone regression checks active in Release/NDEBUG builds.
 * Several checks exercise syscall wrappers, so compiling them out would also
 * silently remove the behavior under test. */
#ifdef NDEBUG
#  undef NDEBUG
#endif
#include <assert.h>
#include <errno.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static int real_mode;
static int clocks, polls, reads, read_eintr, poll_eintr, poll_empty;
static int child_error, short_read, poll_timeout;
static int waits, wait_eintr, lost_child, lose_after_kill, exited, hold_child;
static int groups, first_group, last_group, set_error, delayed_poll;
static int defer_real_waits;
static pid_t host_group;
static int signals, reaped;
static pid_t targets[4];

static void reset(void) {
    real_mode = clocks = polls = reads = read_eintr = poll_eintr = poll_empty = 0;
    child_error = short_read = waits = wait_eintr = lost_child = lose_after_kill = exited = hold_child = 0;
    groups = set_error = signals = reaped = delayed_poll = 0;
    first_group = last_group = 4242;
    host_group = 100;
    memset(targets, 0, sizeof(targets));
}

static int test_clock(clockid_t clock, struct timespec *out) {
    assert(clock == CLOCK_MONOTONIC);
    int tick = clocks++;
    out->tv_sec = tick == 0 || (delayed_poll && tick == 1) ? 0 : 1;
    out->tv_nsec = 0;
    return 0;
}
static int test_poll(struct pollfd *fds, nfds_t count, int timeout) {
    assert(count == 1 && fds[0].fd == 123);
    polls++;
    poll_timeout = timeout;
    if (poll_eintr) { poll_eintr--; errno = EINTR; return -1; }
    if (delayed_poll && polls == 1) return 0;
    return poll_empty ? 0 : 1;
}
static ssize_t test_read(int fd, void *buf, size_t size) {
    assert(fd == 123 && size == sizeof(int));
    reads++;
    if (read_eintr) { read_eintr--; errno = EINTR; return -1; }
    memcpy(buf, &child_error, size);
    return short_read ? 0 : (ssize_t)size;
}
static int test_waitid(idtype_t type, id_t pid, siginfo_t *info, int flags) {
    if (real_mode) {
        if (defer_real_waits && --defer_real_waits > 0) {
            memset(info, 0, sizeof(*info));
            return 0;
        }
        return waitid(type, pid, info, flags);
    }
    assert(type == P_PID && pid == 4242 && !reaped);
    assert((flags & (WEXITED | WNOWAIT)) == (WEXITED | WNOWAIT));
    waits++;
    if (wait_eintr) { wait_eintr--; errno = EINTR; return -1; }
    if (lost_child || (lose_after_kill && signals)) { errno = ECHILD; return -1; }
    int leader_killed = signals && targets[signals - 1] == 4242;
    info->si_pid = (exited || (leader_killed && !hold_child) ||
                    (!(flags & WNOHANG) && !hold_child)) ? 4242 : 0;
    return 0;
}
static pid_t test_getpgid(pid_t pid) {
    if (real_mode) return getpgid(pid);
    assert(pid == 4242 && !reaped);
    int result = groups++ == 0 ? first_group : last_group;
    if (result < 0) errno = ESRCH;
    return result;
}
static pid_t test_getpgrp(void) {
    return real_mode ? getpgrp() : host_group;
}
static int test_setpgid(pid_t pid, pid_t pgid) {
    assert(pid == 4242 && pgid == pid);
    if (set_error) { errno = set_error; return -1; }
    return 0;
}
static int test_kill(pid_t pid, int sig) {
    if (real_mode) return kill(pid, sig);
    assert(!reaped && sig == SIGKILL && signals < 4);
    assert(pid > 0 || pid != -host_group);
    targets[signals++] = pid;
    return 0;
}
static pid_t test_waitpid(pid_t pid, int *status, int flags) {
    if (real_mode) return waitpid(pid, status, flags);
    (void)status;
    assert(pid == 4242 && flags == WNOHANG && !reaped);
    if (hold_child) return 0;
    reaped = 1;
    return pid;
}

#define FAN_POPEN_STARTUP_TEST 1
#define clock_gettime test_clock
#define poll test_poll
#define read test_read
#define waitid test_waitid
#define getpgid test_getpgid
#define getpgrp test_getpgrp
#define setpgid test_setpgid
#define kill test_kill
#define waitpid test_waitpid
#include "../../src/sys/popen.c"
#undef clock_gettime
#undef poll
#undef read
#undef waitid
#undef getpgid
#undef getpgrp
#undef setpgid
#undef kill
#undef waitpid

static void deadline_tests(void) {
    reset();
    assert(wait_pty_ready(123) == 0 && reads == 1 && poll_timeout == 0);
    reset(); read_eintr = 1;
    assert(wait_pty_ready(123) == 0 && reads == 2 && polls == 2);
    reset(); poll_eintr = 1;
    assert(wait_pty_ready(123) == 0 && polls == 2 && poll_timeout == 0);
    reset(); poll_eintr = 100;
    assert(wait_pty_ready(123) == ETIMEDOUT && polls == 2 && reads == 0);
    reset(); read_eintr = 100;
    assert(wait_pty_ready(123) == ETIMEDOUT && reads == 2);
    reset(); delayed_poll = 1;
    assert(wait_pty_ready(123) == 0 && polls == 2 && poll_timeout == 0);
    reset(); poll_empty = 1;
    assert(wait_pty_ready(123) == ETIMEDOUT && reads == 0);
    reset(); child_error = EPERM;
    assert(wait_pty_ready(123) == EPERM);
    reset(); short_read = 1;
    assert(wait_pty_ready(123) == EIO);
}

static void cleanup_tests(void) {
    reset(); cleanup_startup_child(calloc(1, sizeof(startup_cleanup_job_t)), 4242, 1);
    assert(signals == 2 && targets[0] == -4242 && targets[1] == 4242 && reaped);
    reset(); exited = 1;
    cleanup_startup_child(calloc(1, sizeof(startup_cleanup_job_t)), 4242, 1);
    assert(signals == 1 && targets[0] == -4242 && reaped);
    reset(); first_group = last_group = 100;
    cleanup_startup_child(calloc(1, sizeof(startup_cleanup_job_t)), 4242, 0);
    assert(signals == 1 && targets[0] == 4242 && reaped);
    reset(); lost_child = 1;
    cleanup_startup_child(calloc(1, sizeof(startup_cleanup_job_t)), 4242, 1);
    assert(signals == 0 && groups == 0 && !reaped);
    reset(); lose_after_kill = 1;
    cleanup_startup_child(calloc(1, sizeof(startup_cleanup_job_t)), 4242, 1);
    assert(signals == 1 && targets[0] == -4242 && !reaped);
    reset(); hold_child = 1;
    cleanup_startup_child(calloc(1, sizeof(startup_cleanup_job_t)), 4242, 1);
    assert(signals == 2 && targets[0] == -4242 && waits == 102 && !reaped);
    assert(startup_reaper_head && startup_reaper_head == startup_reaper_tail);
    assert(startup_reaper_head->pid == 4242 && startup_reaper_head->group_verified);
    startup_cleanup_job_t *pending = startup_reaper_head;
    startup_reaper_head = startup_reaper_tail = NULL;
    assert(!startup_reaper_cleanup(pending)); /* does not block on a live child */
    hold_child = 0;
    assert(startup_reaper_cleanup(pending) && reaped);
    reset(); wait_eintr = 8;
    cleanup_startup_child(calloc(1, sizeof(startup_cleanup_job_t)), 4242, 1);
    assert(signals == 0 && startup_reaper_head);
    pending = startup_reaper_head;
    startup_reaper_head = startup_reaper_tail = NULL;
    assert(!startup_reaper_cleanup(pending) && signals == 0);
    assert(!startup_reaper_cleanup(pending) && signals == 2);
    assert(startup_reaper_cleanup(pending) && reaped);
    reset(); wait_eintr = 1; exited = 1;
    cleanup_startup_child(calloc(1, sizeof(startup_cleanup_job_t)), 4242, 1);
    assert(signals == 1 && waits == 2 && reaped);
    reset(); cleanup_startup_child(NULL, 0, 1); cleanup_startup_child(NULL, 1, 1);
    assert(signals == 0 && waits == 0);
}

static void group_race_tests(void) {
    int owned;
    reset(); owned = 0;
    assert(establish_child_group(4242, &owned) == 0 && owned && groups == 0);
    reset(); owned = 0; set_error = EACCES;
    assert(establish_child_group(4242, &owned) == 0 && owned);
    reset(); owned = 1; set_error = ESRCH; first_group = -1; exited = 1;
    assert(establish_child_group(4242, &owned) == 0 && !owned && !reaped);
    reset(); owned = 1; set_error = EACCES; first_group = -1;
    assert(establish_child_group(4242, &owned) == EACCES && !owned);
    reset(); owned = 1; set_error = ESRCH; first_group = -1; lost_child = 1;
    assert(establish_child_group(4242, &owned) == ESRCH && !owned);
    reset(); owned = 1; set_error = EPERM; first_group = 100;
    assert(establish_child_group(4242, &owned) == EPERM && !owned && waits == 0);
}

static void real_descendant_test(void) {
    int fds[2];
    assert(pipe(fds) == 0);
    pid_t leader = fork();
    assert(leader >= 0);
    if (leader == 0) {
        close(fds[0]);
        alarm(5); /* safety guard if parent assertion fails */
        if (setsid() < 0) _exit(2);
        pid_t descendant = fork();
        if (descendant < 0) _exit(3);
        if (descendant == 0) {
            alarm(5);
            if (write(fds[1], "r", 1) != 1) _exit(4);
        }
        for (;;) pause();
    }
    close(fds[1]);
    struct pollfd ready = {fds[0], POLLIN, 0};
    assert(poll(&ready, 1, 2000) == 1);
    char token;
    assert(read(fds[0], &token, 1) == 1 && token == 'r');
    assert(getpgid(leader) == leader && leader != getpgrp());

    startup_cleanup_job_t *job = calloc(1, sizeof(*job));
    assert(job);
    real_mode = 1;
    defer_real_waits = 200; /* force bounded caller to hand off */
    cleanup_startup_child(job, leader, 1);
    assert(startup_reaper_head == job && startup_reaper_tail == job);
    startup_reaper_head = startup_reaper_tail = NULL;
    int complete = 0;
    for (int attempt = 0; attempt < 2000 && !complete; attempt++) {
        complete = startup_reaper_cleanup(job);
        if (!complete) usleep(1000);
    }
    assert(complete);
    real_mode = 0;

    ready.revents = 0;
    assert(poll(&ready, 1, 2000) == 1);
    assert(read(fds[0], &token, 1) == 0); /* leader and descendant are gone */
    assert(waitpid(leader, NULL, WNOHANG) == -1 && errno == ECHILD);
    close(fds[0]);
}

int main(void) {
    assert(startup_reaper_ensure() == 0);
    deadline_tests();
    cleanup_tests();
    group_race_tests();
    real_descendant_test();
    puts("popen startup regressions: PASS");
    return 0;
}

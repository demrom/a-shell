// SPDX-License-Identifier: 0BSD
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <sys/wait.h>
#include <unistd.h>

static int event_write;
static volatile sig_atomic_t witness;

static void on_group_signal(int signal) {
    (void)signal;
    int saved = errno;
    char byte = (char)witness;
    if (write(event_write, &byte, 1) != 1) _exit(79);
    errno = saved;
}

static ssize_t read_event(int fd, void *out, size_t size) {
    ssize_t count;
    do { count = read(fd, out, size); } while (count < 0 && errno == EINTR);
    return count;
}

int main(void) {
    int events[2], leader_gate[2], grandchild_gate[2], peer_gate[2];
    if (pipe(events) || pipe(leader_gate) || pipe(grandchild_gate) || pipe(peer_gate)) return 80;
    event_write = events[1];
    struct sigaction handler = {.sa_handler = on_group_signal, .sa_flags = SA_RESTART};
    struct sigaction terminate = {.sa_handler = SIG_DFL};
    if (sigemptyset(&handler.sa_mask) || sigemptyset(&terminate.sa_mask) ||
        sigaction(SIGUSR1, &handler, NULL) || sigaction(SIGTERM, &terminate, NULL)) return 81;
    alarm(10);

    pid_t leader = fork();
    if (leader < 0) return 82;
    if (!leader) {
        close(events[0]); close(leader_gate[1]); close(grandchild_gate[1]);
        close(peer_gate[0]); close(peer_gate[1]);
        char gate;
        if (read_event(leader_gate[0], &gate, 1) != 1 || gate != 'S') _exit(83);
        if (getpgrp() != getpid()) _exit(84);
        witness = 'L';
        pid_t grandchild = fork();
        if (grandchild < 0) _exit(85);
        if (!grandchild) {
            close(leader_gate[0]);
            witness = 'G';
            pid_t me = getpid();
            if (write(event_write, &me, sizeof(me)) != sizeof(me)) _exit(86);
            // Closing the original parent's gate ends this fixture even if a
            // group assertion fails. No unrelated PID is signaled for cleanup.
            (void)read_event(grandchild_gate[0], &gate, 1);
            _exit(87);
        }
        close(grandchild_gate[0]);
        _exit(read_event(leader_gate[0], &gate, 1) == 1 && gate == 'Q' ? 3 : 88);
    }
    close(leader_gate[0]); close(grandchild_gate[0]);
    if (setpgid(leader, leader) || getpgid(leader) != leader || write(leader_gate[1], "S", 1) != 1) return 89;
    pid_t grandchild = -1;
    int status = -1;
    if (read_event(events[0], &grandchild, sizeof(grandchild)) != sizeof(grandchild) || grandchild <= 0 ||
        getpgid(grandchild) != leader || waitpid(grandchild, &status, WNOHANG) != -1 || errno != ECHILD) return 90;

    pid_t peer = fork();
    if (peer < 0) return 91;
    if (!peer) {
        close(events[0]); close(peer_gate[1]); close(leader_gate[1]); close(grandchild_gate[1]);
        if (setpgid(0, 0) || getpgrp() != getpid()) _exit(92);
        witness = 'X';
        char gate;
        if (write(event_write, "N", 1) != 1 || read_event(peer_gate[0], &gate, 1) != 1 || gate != 'P') _exit(93);
        _exit(5);
    }
    close(peer_gate[0]); close(events[1]);
    char a, b;
    if (read_event(events[0], &a, 1) != 1 || a != 'N' || getpgid(peer) != peer ||
        waitpid(0, &status, WNOHANG) != -1 || errno != ECHILD || waitpid(-peer, &status, WNOHANG) != 0) return 94;
    if (killpg(leader, SIGUSR1) || read_event(events[0], &a, 1) != 1 || read_event(events[0], &b, 1) != 1 ||
        !((a == 'G' && b == 'L') || (a == 'L' && b == 'G'))) return 95;
    if (write(leader_gate[1], "Q", 1) != 1 || waitpid(-leader, &status, 0) != leader ||
        !WIFEXITED(status) || WEXITSTATUS(status) != 3) return 96;
    if (waitpid(-leader, &status, WNOHANG) != -1 || errno != ECHILD || killpg(leader, 0) ||
        killpg(leader, SIGUSR1) || read_event(events[0], &a, 1) != 1 || a != 'G') return 97;
    if (killpg(leader, SIGTERM) || waitpid(-peer, &status, WNOHANG) != 0 || write(peer_gate[1], "P", 1) != 1 ||
        waitpid(-1, &status, 0) != peer || !WIFEXITED(status) || WEXITSTATUS(status) != 5) return 98;
    if (read_event(events[0], &a, 1) != 0 || waitpid(-1, &status, WNOHANG) != -1 || errno != ECHILD) return 99;
    alarm(0);
    return puts("process-group-lifetime-ok") < 0;
}

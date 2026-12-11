#include "cpty.h"

#include <errno.h>
#include <signal.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>
#include <util.h>

pid_t cpty_spawn(const char *path, char *const argv[], char *const envp[], const char *cwd,
                 unsigned short cols, unsigned short rows, int *master_fd) {
    struct winsize ws = {0};
    ws.ws_col = cols;
    ws.ws_row = rows;

    int master = -1;
    // forkpty: openpty + fork + в дочернем setsid, TIOCSCTTY и подключение терминала к 0, 1, 2.
    pid_t pid = forkpty(&master, NULL, NULL, &ws);
    if (pid < 0) return -1;

    if (pid == 0) {
        // Только async-signal-safe вызовы до exec.
        struct termios t;
        if (tcgetattr(STDIN_FILENO, &t) == 0) {
            t.c_iflag |= IUTF8;
            tcsetattr(STDIN_FILENO, TCSANOW, &t);
        }
        for (int sig = 1; sig < NSIG; sig++) {
            if (sig != SIGKILL && sig != SIGSTOP) signal(sig, SIG_DFL);
        }
        sigset_t none;
        sigemptyset(&none);
        sigprocmask(SIG_SETMASK, &none, NULL);
        if (cwd != NULL && chdir(cwd) != 0) _exit(126);
        execve(path, argv, envp);
        _exit(127);
    }

    *master_fd = master;
    return pid;
}

int cpty_set_size(int master_fd, unsigned short cols, unsigned short rows) {
    struct winsize ws = {0};
    ws.ws_col = cols;
    ws.ws_row = rows;
    return ioctl(master_fd, TIOCSWINSZ, &ws);
}

int cpty_echo_disabled(int master_fd) {
    struct termios t;
    if (tcgetattr(master_fd, &t) != 0) return 0;
    return (t.c_lflag & ICANON) && !(t.c_lflag & ECHO);
}

int cpty_exit_code(int status) {
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
    return -1;
}

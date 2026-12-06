/* Observe the real terminal before shell startup can repair its descriptors. */
#include <sys/ioctl.h>
#include <fcntl.h>
#include <unistd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
static int finish_observed_output(void) {
    if (getenv("PTY_STDIO_REPORT_ACK")) {
        /* Measure before waiting: this handshake protects the FD oracle's report,
           not the separate contract for output from an immediately exiting leader. */
        fflush(stdout); fflush(stderr);
        puts("PTY_STDIO_REPORT_READY"); fflush(stdout);
        char ack; ssize_t n;
        do { n = read(0, &ack, 1); } while (n < 0 && errno == EINTR);
        if (n != 1 || ack != '!') return 5;
    }
    return 0;
}

int main(int argc, char **argv) {
    const char *mode = argc > 1 ? argv[1] : "report";
    if (!strcmp(mode, "exit")) return 42;
    if (!strcmp(mode, "exit126")) return 126;
    if (!strcmp(mode, "exit127")) return 127;
    if (!strcmp(mode, "read")) {
        char data[128]; ssize_t n = read(0, data, sizeof data - 1);
        if (n <= 0) return 3;
        data[n] = 0; printf("read:%s", data); return finish_observed_output();
    }
    struct winsize size = {0}; char cwd[4096];
    if (ioctl(0, TIOCGWINSZ, &size) || !getcwd(cwd, sizeof cwd)) return 4;
    printf("tty:%d%d%d sid:%d group:%d foreground:%d size:%dx%d px:%dx%d\n",
        isatty(0), isatty(1), isatty(2), getsid(0) == getpid(), getpgrp() == getpid(),
        tcgetpgrp(0) == getpgrp(), size.ws_col, size.ws_row, size.ws_xpixel, size.ws_ypixel);
    printf("cwd:%s env:%s arg:%s\n", cwd, getenv("PTY_PROBE") ? getenv("PTY_PROBE") : "unset", argc > 2 ? argv[2] : "none");
    int extra = 0;
    for (int fd = 3; fd < 256; fd++) if (fcntl(fd, F_GETFD) >= 0) {
        const char *allowed = getenv("PTY_ALLOWED_FDS"); int found = 0;
        while (allowed && *allowed) {
            if (atoi(allowed) == fd) { found = 1; break; }
            allowed = strchr(allowed, ','); if (allowed) allowed++;
        }
        if (!found) extra++;
    }
    printf("unexpected_fds:%d\n", extra);
    puts("COUT"); fputs("CERR\n", stderr);
    return finish_observed_output();
}

/* Deliberately no shell, ACK, sleep or /dev/tty repair in this target. */
#include <stdio.h>
#include <unistd.h>
int main(void) {
    printf("MARU_FAST_APP_STDOUT pid:%d\n", getpid());
    fputs("MARU_FAST_APP_STDERR\n", stderr);
    if (fflush(stdout) || fflush(stderr)) return 3;
    return 0;
}

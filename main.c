#include "ports.h"

#include <errno.h>
#include <limits.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define REFRESH_MS 2000

static void display(const Snapshot *snapshot, bool interactive, const char *message)
{
    if (interactive)
        printf("\033[H\033[2J");
    printf("%-7s %-5s %-8s %8s %12s  %-18s %s\n", "PORT", "PROTO", "PID", "CPU %", "MEM MiB", "ADDRESS", "PROCESS");
    for (size_t i = 0; i < snapshot->port_count; i++) {
        const Port *port = &snapshot->ports[i];
        const Process *process = find_process(snapshot, port->pid);
        printf("%-7u %-5s %-8d ", port->port, port->protocol, port->pid);
        if (process->has_cpu_percent)
            printf("%8.1f ", process->cpu_percent);
        else
            printf("%8s ", "-");
        if (process->measured)
            printf("%12.1f  ", (double)process->resident_bytes / (1024.0 * 1024.0));
        else
            printf("%12s  ", "-");
        printf("%-18s %s\n", port->address, port->name);
    }
    if (snapshot->port_count == 0)
        puts("No visible TCP listeners or bound UDP ports.");
    if (*message)
        printf("\n%s\n", message);
    if (interactive)
        printf("\nRefreshes every 2s | r: refresh | kill PID: terminate | q: quit\n> ");
    fflush(stdout);
}

int main(int argc, char **argv)
{
    if (argc > 2 || (argc == 2 && strcmp(argv[1], "--once") != 0)) {
        fprintf(stderr, "Usage: %s [--once]\n", argv[0]);
        return EXIT_FAILURE;
    }

    bool interactive = argc == 1 && isatty(STDIN_FILENO) && isatty(STDOUT_FILENO);
    Snapshot snapshot = {0};
    char message[160] = "";
    int result = EXIT_SUCCESS;

    if (!refresh(&snapshot)) {
        fputs("Could not read local ports.\n", stderr);
        return EXIT_FAILURE;
    }

    if (!interactive) {
        const struct timespec delay = {.tv_nsec = 250000000};
        nanosleep(&delay, NULL);
        if (!refresh(&snapshot)) {
            fputs("Could not refresh local ports.\n", stderr);
            result = EXIT_FAILURE;
        } else {
            display(&snapshot, false, message);
        }
        release_snapshot(&snapshot);
        return result;
    }

    setvbuf(stdin, NULL, _IONBF, 0);
    display(&snapshot, true, message);
    for (;;) {
        struct pollfd input = {.fd = STDIN_FILENO, .events = POLLIN};
        int ready = poll(&input, 1, REFRESH_MS);
        if (ready < 0) {
            if (errno == EINTR)
                continue;
            perror("poll");
            result = EXIT_FAILURE;
            break;
        }

        if (ready > 0) {
            char command[128];
            if (!fgets(command, sizeof(command), stdin))
                break;
            char *newline = strchr(command, '\n');
            if (!newline) {
                int ch;
                while ((ch = getchar()) != '\n' && ch != EOF)
                    ;
                snprintf(message, sizeof(message), "Command is too long.");
            } else {
                *newline = '\0';
                if (strcmp(command, "q") == 0)
                    break;
                if (strncmp(command, "kill ", 5) == 0) {
                    char *end;
                    const char *value = command + 5;
                    errno = 0;
                    long pid = strtol(value, &end, 10);
                    if (end == value || *end != '\0' || errno == ERANGE)
                        snprintf(message, sizeof(message), "Invalid PID.");
                    else
                        terminate_process(pid > 1 && pid <= INT_MAX
                                              ? find_process(&snapshot, (pid_t)pid) : NULL,
                                          pid, message, sizeof(message));
                } else if (strcmp(command, "r") == 0 || *command == '\0') {
                    *message = '\0';
                } else {
                    snprintf(message, sizeof(message), "Use r, kill PID, or q.");
                }
            }
        }

        if (!refresh(&snapshot)) {
            fputs("\nCould not refresh local ports.\n", stderr);
            result = EXIT_FAILURE;
            break;
        }
        display(&snapshot, true, message);
    }

    release_snapshot(&snapshot);
    return result;
}

#include "ports.h"

#include <ctype.h>
#include <errno.h>
#include <limits.h>
#include <spawn.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static void append_port(Snapshot *snapshot, Port port)
{
    if (snapshot->port_count == snapshot->port_capacity) {
        size_t capacity = snapshot->port_capacity ? snapshot->port_capacity * 2 : 64;
        if (capacity < snapshot->port_capacity || capacity > SIZE_MAX / sizeof(Port)) {
            fputs("Too many ports to display.\n", stderr);
            exit(EXIT_FAILURE);
        }
        Port *ports = realloc(snapshot->ports, capacity * sizeof(*ports));
        if (!ports) {
            perror("realloc");
            exit(EXIT_FAILURE);
        }
        snapshot->ports = ports;
        snapshot->port_capacity = capacity;
    }
    snapshot->ports[snapshot->port_count++] = port;
}

static bool run_lsof(FILE *output, FILE *diagnostics, char *const arguments[])
{
    posix_spawn_file_actions_t actions;
    if (posix_spawn_file_actions_init(&actions) != 0)
        return false;
    int error = posix_spawn_file_actions_adddup2(&actions, fileno(output), STDOUT_FILENO);
    if (!error)
        error = posix_spawn_file_actions_adddup2(&actions, fileno(diagnostics), STDERR_FILENO);

    pid_t child;
    extern char **environ;
    if (!error)
        error = posix_spawn(&child, arguments[0], &actions, NULL, arguments, environ);
    posix_spawn_file_actions_destroy(&actions);
    if (error)
        return false;

    double deadline = clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1e9 + 3.0;
    const struct timespec pause = {.tv_nsec = 20000000};
    int status;
    for (;;) {
        pid_t result = waitpid(child, &status, WNOHANG);
        if (result == child)
            break;
        if (result < 0 && errno != EINTR)
            return false;
        if (clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1e9 >= deadline) {
            kill(child, SIGKILL);
            while (waitpid(child, &status, 0) < 0 && errno == EINTR) {
            }
            return false;
        }
        nanosleep(&pause, NULL);
    }

    rewind(output);
    rewind(diagnostics);
    return WIFEXITED(status) && (WEXITSTATUS(status) == 0
           || (WEXITSTATUS(status) == 1 && fgetc(diagnostics) == EOF && !ferror(diagnostics)));
}

static bool collect_ports(Snapshot *snapshot, char *const arguments[], const char *protocol)
{
    FILE *stream = tmpfile();
    FILE *diagnostics = tmpfile();
    bool success = stream && diagnostics && run_lsof(stream, diagnostics, arguments);
    if (diagnostics)
        fclose(diagnostics);
    if (!success) {
        if (stream)
            fclose(stream);
        return false;
    }

    char *line = NULL;
    size_t capacity = 0;
    Port port = {.protocol = protocol};
    const char *wildcard = "*";

    while (getline(&line, &capacity, stream) >= 0) {
        line[strcspn(line, "\n")] = '\0';
        switch (line[0]) {
        case 'p':
            port.pid = (pid_t)strtol(line + 1, NULL, 10);
            strcpy(port.name, "?");
            break;
        case 'c':
            snprintf(port.name, sizeof(port.name), "%s", line + 1);
            break;
        case 'f':
            wildcard = "*";
            break;
        case 't':
            if (strcmp(line + 1, "IPv4") == 0)
                wildcard = "0.0.0.0";
            else if (strcmp(line + 1, "IPv6") == 0)
                wildcard = "::";
            break;
        case 'n': {
            char *peer = strstr(line + 1, "->");
            if (peer)
                *peer = '\0';

            char *separator = strrchr(line + 1, ':');
            if (!separator || !isdigit((unsigned char)separator[1]) || port.pid <= 0)
                break;

            char *end;
            unsigned long number = strtoul(separator + 1, &end, 10);
            if (*end == '\0' && number > 0 && number <= 65535) {
                *separator = '\0';
                const char *address = line + 1;
                if (strcmp(address, "*") == 0) {
                    address = wildcard;
                } else if (*address == '[' && separator > address && separator[-1] == ']') {
                    separator[-1] = '\0';
                    address++;
                }
                if (!*address || strlen(address) >= sizeof(port.address))
                    break;
                port.port = (unsigned)number;
                strcpy(port.address, address);
                append_port(snapshot, port);
            }
            break;
        }
        }
    }

    free(line);
    bool read_ok = !ferror(stream);
    fclose(stream);
    return read_ok;
}

static int compare_ports(const void *left, const void *right)
{
    const Port *a = left;
    const Port *b = right;
    if (a->port != b->port)
        return a->port < b->port ? -1 : 1;
    int protocol = strcmp(a->protocol, b->protocol);
    if (protocol != 0)
        return protocol;
    if (a->pid != b->pid)
        return a->pid < b->pid ? -1 : 1;
    return strcmp(a->address, b->address);
}

const Process *find_process(const Snapshot *snapshot, pid_t pid)
{
    for (size_t i = 0; i < snapshot->process_count; i++) {
        if (snapshot->processes[i].pid == pid)
            return &snapshot->processes[i];
    }
    return NULL;
}

static bool identify(pid_t pid, struct proc_bsdinfo *identity)
{
    return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, identity, sizeof(*identity))
           == (int)sizeof(*identity);
}

static bool same_process(const struct proc_bsdinfo *a, const struct proc_bsdinfo *b)
{
    return a->pbi_start_tvsec == b->pbi_start_tvsec
           && a->pbi_start_tvusec == b->pbi_start_tvusec;
}

static void sample_process(Process *process, const Process *previous)
{
    process->identified = identify(process->pid, &process->identity);
    struct rusage_info_v2 usage;
    struct timespec now;
    if (!process->identified
        || proc_pid_rusage(process->pid, RUSAGE_INFO_V2, (rusage_info_t *)&usage) != 0
        || clock_gettime(CLOCK_MONOTONIC, &now) != 0)
        return;

    struct proc_bsdinfo current;
    if (!identify(process->pid, &current) || !same_process(&process->identity, &current)) {
        process->identified = false;
        return;
    }

    process->measured = true;
    process->resident_bytes = usage.ri_resident_size;
    process->cpu_ns = usage.ri_user_time + usage.ri_system_time;
    process->sampled_at = (uint64_t)now.tv_sec * 1000000000 + (uint64_t)now.tv_nsec;

    if (previous && previous->measured && same_process(&previous->identity, &process->identity)
        && process->sampled_at > previous->sampled_at && process->cpu_ns >= previous->cpu_ns) {
        process->has_cpu_percent = true;
        process->cpu_percent = 100.0 * (double)(process->cpu_ns - previous->cpu_ns)
                               / (double)(process->sampled_at - previous->sampled_at);
    }
}

void release_snapshot(Snapshot *snapshot)
{
    free(snapshot->ports);
    free(snapshot->processes);
    *snapshot = (Snapshot){0};
}

bool collect_snapshot(const Snapshot *previous, Snapshot *result)
{
    Snapshot next = {0};
    char *tcp[] = {"/usr/sbin/lsof", "-nP", "-a", "-iTCP", "-sTCP:LISTEN", "-Fpctn", NULL};
    char *udp[] = {"/usr/sbin/lsof", "-nP", "-a", "-iUDP", "-Fpctn", NULL};
    if (!collect_ports(&next, tcp, "TCP") || !collect_ports(&next, udp, "UDP")) {
        release_snapshot(&next);
        return false;
    }

    if (next.port_count > 0) {
        qsort(next.ports, next.port_count, sizeof(*next.ports), compare_ports);
        next.processes = calloc(next.port_count, sizeof(*next.processes));
        if (!next.processes) {
            perror("calloc");
            release_snapshot(&next);
            return false;
        }
    }

    size_t unique = 0;
    for (size_t i = 0; i < next.port_count; i++) {
        Port *port = &next.ports[i];
        if (unique > 0 && compare_ports(port, &next.ports[unique - 1]) == 0)
            continue;

        if (!find_process(&next, port->pid)) {
            Process *process = &next.processes[next.process_count++];
            process->pid = port->pid;
            sample_process(process, find_process(previous, port->pid));
        }
        next.ports[unique++] = *port;
    }
    next.port_count = unique;

    *result = next;
    return true;
}

bool refresh(Snapshot *snapshot)
{
    Snapshot next;
    if (!collect_snapshot(snapshot, &next))
        return false;
    release_snapshot(snapshot);
    *snapshot = next;
    return true;
}

PortOccupancy port_occupancy(const Snapshot *snapshot, const Port *port, const Process *target)
{
    PortOccupancy occupancy = PORT_NOT_LISTED;
    for (size_t i = 0; i < snapshot->port_count; i++) {
        const Port *current = &snapshot->ports[i];
        if (current->port != port->port || strcmp(current->protocol, port->protocol) != 0)
            continue;
        if (current->pid == target->pid) {
            const Process *owner = find_process(snapshot, current->pid);
            if (owner && owner->identified && same_process(&owner->identity, &target->identity))
                return PORT_USED_BY_TARGET;
            if (!owner || !owner->identified) {
                occupancy = PORT_OWNER_UNVERIFIED;
                continue;
            }
        }
        if (occupancy != PORT_OWNER_UNVERIFIED)
            occupancy = PORT_USED_BY_OTHER;
    }
    return occupancy;
}

bool process_executable_path(const Process *process, char *path, size_t size)
{
    if (!process || !process->identified || size < PROC_PIDPATHINFO_MAXSIZE || size > UINT32_MAX)
        return false;

    struct proc_bsdinfo current;
    return identify(process->pid, &current) && same_process(&process->identity, &current)
        && proc_pidpath(process->pid, path, (uint32_t)size) > 0
        && identify(process->pid, &current) && same_process(&process->identity, &current);
}

bool terminate_process(const Process *process, long pid, char *message, size_t size)
{
    if (pid <= 1 || pid > INT_MAX || pid == getpid()) {
        snprintf(message, size, "Invalid PID.");
        return false;
    }

    struct proc_bsdinfo current;
    if (!process || process->pid != pid || !process->identified || !identify((pid_t)pid, &current)
        || !same_process(&process->identity, &current)) {
        snprintf(message, size, "PID %ld is no longer available in the current list.", pid);
    } else if (current.pbi_uid != geteuid()) {
        snprintf(message, size, "PID %ld belongs to another user.", pid);
    } else if (kill((pid_t)pid, SIGTERM) == -1) {
        snprintf(message, size, "PID %ld: %s", pid, strerror(errno));
    } else {
        snprintf(message, size, "Sent SIGTERM to PID %ld.", pid);
        return true;
    }
    return false;
}

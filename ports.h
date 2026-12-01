#ifndef PORTS_H
#define PORTS_H

#include <libproc.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct {
    pid_t pid;
    struct proc_bsdinfo identity;
    bool identified;
    bool measured;
    uint64_t cpu_ns;
    uint64_t resident_bytes;
    uint64_t sampled_at;
    double cpu_percent;
    bool has_cpu_percent;
} Process;

typedef struct {
    unsigned port;
    const char *protocol;
    pid_t pid;
    char name[128];
    char address[128];
} Port;

typedef struct {
    Port *ports;
    size_t port_count;
    size_t port_capacity;
    Process *processes;
    size_t process_count;
} Snapshot;

typedef enum {
    PORT_NOT_LISTED,
    PORT_USED_BY_TARGET,
    PORT_USED_BY_OTHER,
    PORT_OWNER_UNVERIFIED
} PortOccupancy;

PortOccupancy port_occupancy(const Snapshot *snapshot, const Port *port, const Process *target);
bool collect_snapshot(const Snapshot *previous, Snapshot *result);
bool refresh(Snapshot *snapshot);
void release_snapshot(Snapshot *snapshot);
const Process *find_process(const Snapshot *snapshot, pid_t pid);
bool process_executable_path(const Process *process, char *path, size_t size);
bool terminate_process(const Process *process, long pid, char *message, size_t size);

#endif

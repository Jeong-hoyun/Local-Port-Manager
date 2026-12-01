#include "ports.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int verify_occupancy(void)
{
    Port tcp = {.port = 3000, .protocol = "TCP", .pid = 123};
    Port udp = {.port = 3000, .protocol = "UDP", .pid = 456};
    Port ports[] = {tcp, udp};
    Process target = {.pid = tcp.pid, .identified = true, .identity.pbi_start_tvsec = 1};
    Process owner = target;
    Snapshot snapshot = {.ports = ports, .port_count = 2, .processes = &owner, .process_count = 1};

    if (port_occupancy(&snapshot, &tcp, &target) != PORT_USED_BY_TARGET)
        return EXIT_FAILURE;
    owner.identified = false;
    if (port_occupancy(&snapshot, &tcp, &target) != PORT_OWNER_UNVERIFIED)
        return EXIT_FAILURE;
    owner.identified = true;
    owner.identity.pbi_start_tvsec++;
    if (port_occupancy(&snapshot, &tcp, &target) != PORT_USED_BY_OTHER)
        return EXIT_FAILURE;
    snapshot.ports = &ports[1];
    snapshot.port_count = 1;
    if (port_occupancy(&snapshot, &tcp, &target) != PORT_NOT_LISTED)
        return EXIT_FAILURE;

    puts("PASS: occupancy classification and PID reuse");
    return EXIT_SUCCESS;
}

int main(int argc, char **argv)
{
    if (argc == 2 && strcmp(argv[1], "verify-occupancy") == 0)
        return verify_occupancy();

    if (argc != 1 && (argc != 3 || strcmp(argv[1], "terminate") != 0))
        return EXIT_FAILURE;

    Snapshot snapshot = {0};
    if (!refresh(&snapshot)) {
        fputs("Failed to collect sockets.\n", stderr);
        return EXIT_FAILURE;
    }

    int result = EXIT_SUCCESS;
    if (argc == 3) {
        pid_t pid = (pid_t)strtol(argv[2], NULL, 10);
        char message[160];
        if (!terminate_process(find_process(&snapshot, pid), pid, message, sizeof(message))) {
            fprintf(stderr, "%s\n", message);
            result = EXIT_FAILURE;
        }
    } else {
        for (size_t i = 0; i < snapshot.port_count; i++) {
            const Port *port = &snapshot.ports[i];
            printf("%s\t%s\t%u\t%d\n", port->protocol, port->address, port->port, port->pid);
        }
    }

    release_snapshot(&snapshot);
    return result;
}

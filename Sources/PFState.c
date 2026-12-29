#include "Relay.h"
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <net/if.h>
#include <stddef.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <string.h>
#include <unistd.h>

// Darwin's pfioc_state_kill ABI is published in XNU bsd/net/pfvar.h
// but is not shipped in the macOS SDK. Keep only the fields we use.
struct pf_endpoint_match {
    uint32_t address[4];
    uint32_t mask[4];
    _Alignas(8) unsigned char unused_address_fields[20];
    uint16_t ports[2];
    uint8_t port_operation;
    uint8_t unused_transport_fields[3];
};

struct pf_state_kill {
    uint8_t family;
    uint8_t protocol;
    uint8_t protocol_variant;
    uint8_t padding;
    struct pf_endpoint_match source;
    struct pf_endpoint_match destination;
    char interface[IFNAMSIZ];
    char owner[64];
};

_Static_assert(offsetof(struct pf_endpoint_match, ports) == 52, "PF transport offset");
_Static_assert(offsetof(struct pf_state_kill, destination) == 72, "PF destination offset");
_Static_assert(sizeof(struct pf_state_kill) == 216, "PF state ioctl size");

#define NR_DIOCKILLSTATES _IOWR('D', 41, struct pf_state_kill)

int nr_pf_clear_udp_endpoint(const char *address, uint16_t port, unsigned *removed) {
    const uint8_t match_equal = 2; // PF_OP_EQ
    struct pf_state_kill request = { .family = AF_INET, .protocol = IPPROTO_UDP };
    if (port == 0 || inet_pton(AF_INET, address, request.destination.address) != 1)
        return EINVAL;

    request.destination.mask[0] = UINT32_MAX;
    request.destination.ports[0] = htons(port);
    request.destination.port_operation = match_equal;

    int fd = open("/dev/pf", O_RDWR | O_CLOEXEC);
    if (fd < 0)
        return errno;

    int error = ioctl(fd, NR_DIOCKILLSTATES, &request) < 0 ? errno : 0;
    close(fd);
    if (error == 0)
        *removed = request.family; // XNU returns the count in psk_af.
    return error;
}

int nr_pf_socket(const char *path, int listener) {
    struct sockaddr_un address = { .sun_family = AF_UNIX };
    if (strlcpy(address.sun_path, path, sizeof(address.sun_path)) >= sizeof(address.sun_path)) {
        errno = ENAMETOOLONG;
        return -1;
    }
    address.sun_len = SUN_LEN(&address);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0)
        return -1;
    if (fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 &&
        (listener ? bind(fd, (struct sockaddr *)&address, address.sun_len) == 0 && listen(fd, 4) == 0
                  : connect(fd, (struct sockaddr *)&address, address.sun_len) == 0))
        return fd;
    int error = errno;
    close(fd);
    errno = error;
    return -1;
}

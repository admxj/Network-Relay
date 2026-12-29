#pragma once
#include <stdint.h>
#ifdef __APPLE__
int nr_pf_clear_udp_endpoint(const char *address, uint16_t port, unsigned *removed);
int nr_pf_socket(const char *path, int listener);
#endif

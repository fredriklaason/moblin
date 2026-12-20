#include <arpa/inet.h>
#define htobe16 htons
#define htobe32 htonl
#define be16toh ntohs
#define be32toh ntohl
#define CLOCK_MONOTONIC_COARSE CLOCK_MONOTONIC

#include <arpa/inet.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <srt.h>

static int check(int rc) {
    if (rc == SRT_ERROR) {
        fprintf(stderr, "%s\n", srt_getlasterror_str());
        exit(1);
    }
    return rc;
}

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    check(srt_startup());
    int s = check(srt_create_socket());
    int latency = atoi(argv[1]), ttl = 30, enabled = 1;
    check(srt_setsockflag(s, SRTO_LATENCY, &latency, sizeof latency));
    check(srt_setsockflag(s, SRTO_SRTLAPATCHES, &enabled, sizeof enabled));
    check(srt_setsockflag(s, SRTO_LOSSMAXTTL, &ttl, sizeof ttl));
    struct sockaddr_in addr = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    int length = sizeof addr;
    check(srt_bind(s, (struct sockaddr *)&addr, length));
    check(srt_getsockname(s, (struct sockaddr *)&addr, &length));
    check(srt_listen(s, 1));
    setbuf(stdout, NULL);
    fwrite(&addr.sin_port, 2, 1, stdout);
    int peer = check(srt_accept(s, NULL, NULL));
    for (;;) {
        char packet[1500];
        SRT_MSGCTRL ctrl;
        srt_msgctrl_init(&ctrl);
        int n = check(srt_recvmsg2(peer, packet, sizeof packet, &ctrl));
        uint32_t header[] = {htonl(ctrl.pktseq), htonl(n)};
        if (fwrite(header, sizeof header, 1, stdout) != 1 || fwrite(packet, n, 1, stdout) != 1) return 1;
    }
}

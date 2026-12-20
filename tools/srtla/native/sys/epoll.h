#include <sys/event.h>
#define EPOLLIN 1
#define EPOLL_CTL_ADD 1
#define EPOLL_CTL_DEL 2
struct epoll_event { unsigned events; union { void *ptr; } data; };
static int epoll_create(int size) { return kqueue(); }
static int epoll_ctl(int q, int op, int fd, struct epoll_event *ev) {
    struct kevent change;
    EV_SET(&change, fd, EVFILT_READ, op == EPOLL_CTL_ADD ? EV_ADD : EV_DELETE, 0, 0,
           op == EPOLL_CTL_ADD ? ev->data.ptr : NULL);
    return kevent(q, &change, 1, NULL, 0, NULL);
}
static int epoll_wait(int q, struct epoll_event *ev, int count, int ms) {
    struct timespec timeout = {ms / 1000, (ms % 1000) * 1000000};
    struct kevent ready[count];
    int n = kevent(q, NULL, 0, ready, count, &timeout);
    for (int i = 0; i < n; i++) ev[i].data.ptr = ready[i].udata;
    return n;
}

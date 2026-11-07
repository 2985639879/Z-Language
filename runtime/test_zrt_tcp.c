/* test_zrt_tcp.c — M2-26 generic TCP server runtime test (FastCGI base).
 *
 * Loopback-only: listen(port 0) -> bound port -> zrt_net_connect -> accept ->
 * bidirectional send/recv -> close, plus accept timeout, port conflict,
 * invalid arguments, accepted-socket options and scope-cancellation of a
 * blocked accept().
 *
 * Build & run:
 *   zig cc -std=c11 -O2 -Wall -Wextra -Werror -pthread runtime/zrt.c \
 *       runtime/test_zrt_tcp.c -I runtime -o /tmp/zrt_tcp_test && /tmp/zrt_tcp_test
 */
#define _POSIX_C_SOURCE 200809L

#include "zrt.h"

#include <arpa/inet.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

static int g_checks;
static int g_failures;

static void check(int ok, const char *what) {
    g_checks += 1;
    if (!ok) {
        g_failures += 1;
        printf("FAIL: %s\n", what);
    }
}

static zstr zs(const char *s) {
    return zstr_make((const uint8_t *)s, strlen(s));
}

/* ------------------------------------------------------------------------- */
/* Tests                                                                     */
/* ------------------------------------------------------------------------- */

static void test_error_names(void) {
    check(strcmp(zrt_error_name((uint32_t)ZRT_ERR_NET_LISTEN), "NetListen") == 0,
          "tcp: error name NetListen");
    check(strcmp(zrt_error_name((uint32_t)ZRT_ERR_NET_TIMEOUT), "NetTimeout") == 0,
          "tcp: error name NetTimeout");
}

static void test_listen_accept_roundtrip(void) {
    int64_t lfd;
    int64_t cfd;
    int64_t sfd;
    int port;
    uint8_t buf[64];
    struct timeval tv;
    socklen_t tvlen = (socklen_t)sizeof tv;
    int nodelay = 0;
    socklen_t ndlen = (socklen_t)sizeof nodelay;

    lfd = zrt_tcp_listen(zs("127.0.0.1"), 0);
    check(lfd >= 0, "tcp: listen on 127.0.0.1:0");
    if (lfd < 0) return;
    port = zrt_tcp_listen_port(lfd);
    check(port > 0 && port <= 65535, "tcp: listen_port returns the kernel port");

    cfd = zrt_net_connect(zs("127.0.0.1"), (uint16_t)port);
    check(cfd >= 0, "tcp: client connect");
    if (cfd < 0) {
        (void)zrt_tcp_listen_close(lfd);
        return;
    }
    sfd = zrt_tcp_accept(lfd);
    check(sfd >= 0, "tcp: accept returns a connection fd");
    if (sfd < 0) {
        (void)zrt_net_close(cfd);
        (void)zrt_tcp_listen_close(lfd);
        return;
    }
    memset(&tv, 0, sizeof tv);
    check(getsockopt((int)sfd, SOL_SOCKET, SO_RCVTIMEO, &tv, &tvlen) == 0 &&
              tv.tv_sec == 5,
          "tcp: accepted fd has a 5 s receive timeout");
    check(getsockopt((int)sfd, IPPROTO_TCP, TCP_NODELAY, &nodelay, &ndlen) == 0 &&
              nodelay != 0,
          "tcp: accepted fd has TCP_NODELAY");

    check(zrt_net_send(cfd, (uint8_t *)"ping", 4u) == 4, "tcp: client send");
    memset(buf, 0, sizeof buf);
    check(zrt_net_recv(sfd, buf, sizeof buf) == 4 && memcmp(buf, "ping", 4u) == 0,
          "tcp: server receives client payload");
    check(zrt_net_send(sfd, (uint8_t *)"pong!", 5u) == 5, "tcp: server send");
    memset(buf, 0, sizeof buf);
    check(zrt_net_recv(cfd, buf, sizeof buf) == 5 && memcmp(buf, "pong!", 5u) == 0,
          "tcp: client receives server payload");
    check(zrt_net_close(cfd) == 0, "tcp: client close");
    check(zrt_net_close(sfd) == 0, "tcp: accepted close");
    check(zrt_tcp_listen_close(lfd) == 0, "tcp: listener close");
}

static void test_bulk_roundtrip(void) {
    enum { N = 4096 };
    int64_t lfd;
    int64_t cfd;
    int64_t sfd;
    int port;
    uint8_t *out = (uint8_t *)malloc(N);
    uint8_t *in = (uint8_t *)malloc(N);
    size_t got = 0u;
    size_t i;
    int ok;

    check(out != NULL && in != NULL, "tcp bulk: buffers allocated");
    if (out == NULL || in == NULL) {
        free(out);
        free(in);
        return;
    }
    for (i = 0; i < N; i++) out[i] = (uint8_t)(i * 7u + 3u);
    lfd = zrt_tcp_listen(zs("127.0.0.1"), 0);
    check(lfd >= 0, "tcp bulk: listener");
    if (lfd < 0) {
        free(out);
        free(in);
        return;
    }
    port = zrt_tcp_listen_port(lfd);
    cfd = zrt_net_connect(zs("127.0.0.1"), (uint16_t)port);
    check(cfd >= 0, "tcp bulk: client connect");
    ok = cfd >= 0;
    if (ok) {
        sfd = zrt_tcp_accept(lfd);
        check(sfd >= 0, "tcp bulk: accept");
        if (sfd >= 0) {
            ok = zrt_net_send(cfd, out, N) == (int64_t)N;
            while (ok && got < N) {
                int64_t r = zrt_net_recv(sfd, in + got, N - got);
                if (r <= 0) {
                    ok = 0;
                    break;
                }
                got += (size_t)r;
            }
            check(ok && got == N, "tcp bulk: server received 4 KiB");
            check(got == N && memcmp(in, out, N) == 0, "tcp bulk: payload intact");
            ok = zrt_net_send(sfd, in, N) == (int64_t)N;
            got = 0u;
            while (ok && got < N) {
                int64_t r = zrt_net_recv(cfd, in + got, N - got);
                if (r <= 0) {
                    ok = 0;
                    break;
                }
                got += (size_t)r;
            }
            check(ok && got == N, "tcp bulk: client received the echo");
            (void)zrt_net_close(sfd);
        }
        (void)zrt_net_close(cfd);
    }
    (void)zrt_tcp_listen_close(lfd);
    free(out);
    free(in);
}

static void test_accept_timeout(void) {
    int64_t lfd = zrt_tcp_listen(zs("127.0.0.1"), 0);
    uint64_t t0;
    uint64_t elapsed;
    int64_t rc;
    check(lfd >= 0, "tcp timeout: listener");
    if (lfd < 0) return;
    t0 = zrt_now_ns();
    rc = zrt_tcp_accept(lfd);
    elapsed = zrt_now_ns() - t0;
    check(rc == (int64_t)ZRT_ERR_NET_TIMEOUT, "tcp timeout: accept -> NetTimeout");
    check(elapsed >= 4000000000ull && elapsed <= 6500000000ull,
          "tcp timeout: accept returned after 4-6.5 s");
    check(zrt_tcp_listen_close(lfd) == 0, "tcp timeout: listener close");
}

typedef struct accept_arg {
    int64_t listen_fd;
} accept_arg;

/* Spawned task args are copied by the runtime, so the result goes through an
 * atomic global (not through the copied args block). */
static zrt_atomic_i32 g_accept_rc;
static zrt_atomic_i32 g_accept_rc_ready;

static void *task_accept(void *arg) {
    accept_arg *a = (accept_arg *)arg;
    int64_t rc = zrt_tcp_accept(a->listen_fd);
    zrt_atomic_i32_store(&g_accept_rc, (int32_t)rc);
    zrt_atomic_i32_store(&g_accept_rc_ready, 1);
    return NULL;
}

/* A blocked accept() must observe scope cancellation within ~100 ms slices. */
static void test_accept_cancel(void) {
    int64_t lfd = zrt_tcp_listen(zs("127.0.0.1"), 0);
    accept_arg a;
    zrt_scope *s;
    uint64_t t0;
    uint64_t elapsed;
    int expected;
    check(lfd >= 0, "tcp cancel: listener");
    if (lfd < 0) return;
    a.listen_fd = lfd;
    zrt_atomic_i32_store(&g_accept_rc, 0);
    zrt_atomic_i32_store(&g_accept_rc_ready, 0);
    s = zrt_scope_enter();
    check(zrt_spawn(s, task_accept, &a, sizeof a) == 0, "tcp cancel: spawned accept task");
    zrt_sleep_ns(100000000ull);
    t0 = zrt_now_ns();
    zrt_scope_cancel(s);
    check(zrt_scope_leave(s) == 0, "tcp cancel: accept task joined cleanly");
    elapsed = zrt_now_ns() - t0;
    expected = (int)zrt_error_code("cancelled");
    if (expected == 0) expected = (int)ZRT_ERR_CANCELLED;
    check((int64_t)zrt_atomic_i32_load(&g_accept_rc) == (int64_t)expected,
          "tcp cancel: blocked accept returned the cancellation code");
    check(elapsed < 2000000000ull, "tcp cancel: cancellation observed < 2 s");
    check(zrt_tcp_listen_close(lfd) == 0, "tcp cancel: listener close");
}

static void test_port_conflict(void) {
    int64_t lfd1 = zrt_tcp_listen(zs("127.0.0.1"), 0);
    int64_t lfd2;
    int port;
    check(lfd1 >= 0, "tcp conflict: first listener");
    if (lfd1 < 0) return;
    port = zrt_tcp_listen_port(lfd1);
    check(port > 0, "tcp conflict: first port");
    lfd2 = zrt_tcp_listen(zs("127.0.0.1"), (uint16_t)port);
    check(lfd2 == (int64_t)ZRT_ERR_NET_LISTEN,
          "tcp conflict: second listen on the same port -> NetListen");
    (void)zrt_tcp_listen_close(lfd1);
}

static void test_invalid_arguments(void) {
    char long_host[300];
    char nul_host[8] = {'a', 'b', 'c', '\0', 'd', 'e', 'f', 'g'};
    zstr h;
    int64_t lfd;
    int64_t rc;

    memset(long_host, 'a', sizeof long_host - 1u);
    long_host[sizeof long_host - 1u] = '\0';
    check(zrt_tcp_listen(zstr_make((const uint8_t *)long_host, strlen(long_host)), 0) ==
              (int64_t)ZRT_ERR_NET_INVALID,
          "tcp invalid: oversized host -> NetInvalid");
    h.ptr = (const uint8_t *)nul_host;
    h.len = sizeof nul_host;
    check(zrt_tcp_listen(h, 0) == (int64_t)ZRT_ERR_NET_INVALID,
          "tcp invalid: host with embedded NUL -> NetInvalid");
    check(zrt_tcp_accept(-1) == (int64_t)ZRT_ERR_NET_INVALID,
          "tcp invalid: accept on bad fd -> NetInvalid");
    check(zrt_tcp_listen_close(-1) == ZRT_ERR_NET_INVALID,
          "tcp invalid: listen_close on bad fd -> NetInvalid");
    check(zrt_tcp_listen_port(-1) == -1, "tcp invalid: listen_port on bad fd -> -1");
    /* empty host means wildcard: must bind successfully on an ephemeral port */
    lfd = zrt_tcp_listen(zstr_make(NULL, 0u), 0);
    check(lfd >= 0, "tcp: empty host = wildcard listener");
    if (lfd >= 0) {
        check(zrt_tcp_listen_port(lfd) > 0, "tcp: wildcard listener has a port");
        (void)zrt_tcp_listen_close(lfd);
    }
    /* closed listener: accept fails (IO/INVALID, must be negative) */
    lfd = zrt_tcp_listen(zs("127.0.0.1"), 0);
    if (lfd >= 0) {
        (void)zrt_tcp_listen_close(lfd);
        rc = zrt_tcp_accept(lfd);
        check(rc < 0, "tcp invalid: accept on a closed listener fails");
    }
}

int main(void) {
    test_error_names();
    test_listen_accept_roundtrip();
    test_bulk_roundtrip();
    test_accept_timeout();
    test_accept_cancel();
    test_port_conflict();
    test_invalid_arguments();
    printf("zrt tcp tests: %d checks, %d failures\n", g_checks, g_failures);
    return g_failures == 0 ? 0 : 1;
}

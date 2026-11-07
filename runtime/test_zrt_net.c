/* test_zrt_net.c — M2-21 TCP client runtime test (RFC/M2-21).
 *
 * Loopback-only, hermetic: raw POSIX listener/echo threads in this process
 * exercise zrt_net_connect/send/recv/close/set_timeout and every error path
 * (refused, resolve failure, EOF, receive timeout).
 *
 * Build & run:
 *   zig cc -std=c11 -O2 -Wall -Wextra -Werror -pthread runtime/zrt.c \
 *       runtime/test_zrt_net.c -I runtime -o /tmp/zrt_net_test && /tmp/zrt_net_test
 */
#define _POSIX_C_SOURCE 200809L

#include "zrt.h"

#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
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

static void sleep_ms(long ms) {
    struct timespec ts;
    ts.tv_sec = ms / 1000;
    ts.tv_nsec = (ms % 1000) * 1000000L;
    (void)nanosleep(&ts, NULL);
}

/* ------------------------------------------------------------------------- */
/* Raw loopback listener + server threads (stand-in for a peer)              */
/* ------------------------------------------------------------------------- */

typedef struct listener {
    int fd;
    int port;
} listener;

static int listener_start(listener *l) {
    int fd;
    struct sockaddr_in sa;
    socklen_t slen = sizeof sa;
    int one = 1;
    fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return 0;
    (void)setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    memset(&sa, 0, sizeof sa);
    sa.sin_family = AF_INET;
    sa.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    sa.sin_port = 0;
    if (bind(fd, (struct sockaddr *)&sa, sizeof sa) != 0) {
        close(fd);
        return 0;
    }
    if (listen(fd, 8) != 0) {
        close(fd);
        return 0;
    }
    if (getsockname(fd, (struct sockaddr *)&sa, &slen) != 0) {
        close(fd);
        return 0;
    }
    l->fd = fd;
    l->port = (int)ntohs(sa.sin_port);
    return 1;
}

static void listener_stop(listener *l) {
    if (l->fd >= 0) close(l->fd);
    l->fd = -1;
}

/* Accept one connection and echo everything until EOF. */
static void *echo_main(void *arg) {
    listener *l = (listener *)arg;
    int cfd = accept(l->fd, NULL, NULL);
    uint8_t buf[4096];
    if (cfd < 0) return NULL;
    for (;;) {
        ssize_t n = recv(cfd, buf, sizeof buf, 0);
        size_t sent = 0;
        if (n <= 0) break;
        while (sent < (size_t)n) {
            ssize_t w = send(cfd, buf + sent, (size_t)n - sent, MSG_NOSIGNAL);
            if (w <= 0) {
                close(cfd);
                return NULL;
            }
            sent += (size_t)w;
        }
    }
    close(cfd);
    return NULL;
}

/* Accept one connection and close it immediately (client sees EOF). */
static void *close_immediately_main(void *arg) {
    listener *l = (listener *)arg;
    int cfd = accept(l->fd, NULL, NULL);
    if (cfd >= 0) close(cfd);
    return NULL;
}

/* Accept one connection and hold it silently until *stop is set. */
typedef struct silent_arg {
    listener *l;
    zrt_atomic_i32 *stop;
} silent_arg;

static void *silent_main(void *arg) {
    silent_arg *a = (silent_arg *)arg;
    int cfd = accept(a->l->fd, NULL, NULL);
    if (cfd < 0) return NULL;
    while (zrt_atomic_i32_load(a->stop) == 0) sleep_ms(5);
    close(cfd);
    return NULL;
}

/* ------------------------------------------------------------------------- */
/* Tests                                                                     */
/* ------------------------------------------------------------------------- */

static void test_error_names(void) {
    check(strcmp(zrt_error_name((uint32_t)ZRT_ERR_NET_RESOLVE), "NetResolve") == 0,
          "net: error name NetResolve");
    check(strcmp(zrt_error_name((uint32_t)ZRT_ERR_NET_CONNECT), "NetConnect") == 0,
          "net: error name NetConnect");
    check(strcmp(zrt_error_name((uint32_t)ZRT_ERR_NET_IO), "NetIo") == 0,
          "net: error name NetIo");
    check(strcmp(zrt_error_name((uint32_t)ZRT_ERR_NET_INVALID), "NetInvalid") == 0,
          "net: error name NetInvalid");
}

static void test_echo_roundtrip(void) {
    listener l;
    pthread_t th;
    int64_t fd;
    uint8_t buf[64];
    const char *msg = "hello tcp client";

    check(listener_start(&l), "echo: listener started");
    if (l.fd < 0) return;
    check(pthread_create(&th, NULL, echo_main, &l) == 0, "echo: server thread spawned");
    fd = zrt_net_connect(zs("127.0.0.1"), (uint16_t)l.port);
    check(fd >= 0, "echo: zrt_net_connect succeeded");
    if (fd >= 0) {
        check(zrt_net_send(fd, (uint8_t *)msg, strlen(msg)) == (int64_t)strlen(msg),
              "echo: send-all returned the byte count");
        memset(buf, 0, sizeof buf);
        check(zrt_net_recv(fd, buf, sizeof buf) == (int64_t)strlen(msg),
              "echo: recv returned the echoed byte count");
        check(memcmp(buf, msg, strlen(msg)) == 0, "echo: echoed payload matches");
        check(zrt_net_send(fd, (uint8_t *)"second", 6u) == 6, "echo: second send");
        memset(buf, 0, sizeof buf);
        check(zrt_net_recv(fd, buf, sizeof buf) == 6 && memcmp(buf, "second", 6u) == 0,
              "echo: second echo");
        check(zrt_net_close(fd) == 0, "echo: close returns 0");
    }
    pthread_join(th, NULL);
    listener_stop(&l);
}

static void test_large_transfer(void) {
    enum { N = 65536 };
    listener l;
    pthread_t th;
    int64_t fd;
    uint8_t *out = (uint8_t *)malloc(N);
    uint8_t *in = (uint8_t *)malloc(N);
    size_t got = 0;
    size_t i;
    int ok;

    check(out != NULL && in != NULL, "large: buffers allocated");
    if (out == NULL || in == NULL) {
        free(out);
        free(in);
        return;
    }
    for (i = 0; i < N; i++) out[i] = (uint8_t)(i * 31u + 7u);
    check(listener_start(&l), "large: listener started");
    if (l.fd < 0) {
        free(out);
        free(in);
        return;
    }
    check(pthread_create(&th, NULL, echo_main, &l) == 0, "large: echo thread spawned");
    fd = zrt_net_connect(zs("127.0.0.1"), (uint16_t)l.port);
    check(fd >= 0, "large: connect");
    ok = fd >= 0;
    if (ok) {
        ok = zrt_net_send(fd, out, N) == (int64_t)N;
        check(ok, "large: send-all 64 KiB");
        while (got < N) {
            int64_t n = zrt_net_recv(fd, in + got, N - got);
            if (n <= 0) {
                ok = 0;
                break;
            }
            got += (size_t)n;
        }
        check(ok && got == N, "large: recv loop got 64 KiB");
        check(got == N && memcmp(in, out, N) == 0, "large: payload roundtrip intact");
        (void)zrt_net_close(fd);
    }
    pthread_join(th, NULL);
    listener_stop(&l);
    free(out);
    free(in);
}

static void test_connection_refused(void) {
    listener l;
    int64_t fd;
    check(listener_start(&l), "refused: listener started");
    if (l.fd < 0) return;
    /* close the listening socket: nothing listens on l.port any more */
    listener_stop(&l);
    fd = zrt_net_connect(zs("127.0.0.1"), (uint16_t)l.port);
    check(fd == (int64_t)ZRT_ERR_NET_CONNECT, "refused: connect -> NetConnect");
}

static void test_invalid_arguments(void) {
    char long_host[300];
    char nul_host[8] = {'a', 'b', 'c', '\0', 'd', 'e', 'f', 'g'};
    zstr h;
    uint8_t buf[8] = "x";

    memset(long_host, 'a', sizeof long_host - 1u);
    long_host[sizeof long_host - 1u] = '\0';
    check(zrt_net_connect(zstr_make(NULL, 0u), 80) == (int64_t)ZRT_ERR_NET_RESOLVE,
          "invalid: empty host -> NetResolve");
    check(zrt_net_connect(zstr_make((const uint8_t *)long_host, strlen(long_host)), 80) ==
              (int64_t)ZRT_ERR_NET_RESOLVE,
          "invalid: oversized host -> NetResolve");
    h.ptr = (const uint8_t *)nul_host;
    h.len = sizeof nul_host;
    check(zrt_net_connect(h, 80) == (int64_t)ZRT_ERR_NET_RESOLVE,
          "invalid: host with embedded NUL -> NetResolve");
    check(zrt_net_connect(zs("127.0.0.1"), 0u) == (int64_t)ZRT_ERR_NET_INVALID,
          "invalid: port 0 -> NetInvalid");
    check(zrt_net_send(-1, buf, 1u) == (int64_t)ZRT_ERR_NET_INVALID,
          "invalid: send on bad fd -> NetInvalid");
    check(zrt_net_recv(-1, buf, 1u) == (int64_t)ZRT_ERR_NET_INVALID,
          "invalid: recv on bad fd -> NetInvalid");
    check(zrt_net_close(-1) == ZRT_ERR_NET_INVALID, "invalid: close bad fd -> NetInvalid");
    check(zrt_net_set_timeout(-1, 100) == ZRT_ERR_NET_INVALID,
          "invalid: set_timeout bad fd -> NetInvalid");
}

static void test_eof(void) {
    listener l;
    pthread_t th;
    int64_t fd;
    uint8_t buf[16];
    check(listener_start(&l), "eof: listener started");
    if (l.fd < 0) return;
    check(pthread_create(&th, NULL, close_immediately_main, &l) == 0,
          "eof: closing peer thread spawned");
    fd = zrt_net_connect(zs("127.0.0.1"), (uint16_t)l.port);
    check(fd >= 0, "eof: connect");
    if (fd >= 0) {
        check(zrt_net_recv(fd, buf, sizeof buf) == 0, "eof: recv returns 0 on peer close");
        check(zrt_net_close(fd) == 0, "eof: close");
    }
    pthread_join(th, NULL);
    listener_stop(&l);
}

/* set_timeout: a silent peer must make recv fail with NetIo well before the
 * default 5 s timeout. */
static void test_timeout_set(void) {
    listener l;
    pthread_t th;
    silent_arg a;
    zrt_atomic_i32 stop = zrt_atomic_i32_new(0);
    int64_t fd;
    uint8_t buf[16];
    uint64_t t0;
    uint64_t elapsed;

    check(listener_start(&l), "timeout-set: listener started");
    if (l.fd < 0) return;
    a.l = &l;
    a.stop = &stop;
    check(pthread_create(&th, NULL, silent_main, &a) == 0, "timeout-set: peer thread spawned");
    fd = zrt_net_connect(zs("127.0.0.1"), (uint16_t)l.port);
    check(fd >= 0, "timeout-set: connect");
    if (fd >= 0) {
        check(zrt_net_set_timeout(fd, 200) == 0, "timeout-set: set_timeout 200 ms");
        t0 = zrt_now_ns();
        check(zrt_net_recv(fd, buf, sizeof buf) == (int64_t)ZRT_ERR_NET_IO,
              "timeout-set: recv -> NetIo on timeout");
        elapsed = zrt_now_ns() - t0;
        check(elapsed <= 2000000000ull, "timeout-set: recv timeout fired within 2 s");
        check(zrt_net_close(fd) == 0, "timeout-set: close");
    }
    zrt_atomic_i32_store(&stop, 1);
    pthread_join(th, NULL);
    listener_stop(&l);
}

/* Default SO_RCVTIMEO (5 s): a silent peer must make recv fail with NetIo and
 * the elapsed time must stay under 6 s. */
static void test_timeout_default(void) {
    listener l;
    pthread_t th;
    silent_arg a;
    zrt_atomic_i32 stop = zrt_atomic_i32_new(0);
    int64_t fd;
    uint8_t buf[16];
    uint64_t t0;
    uint64_t elapsed;

    check(listener_start(&l), "timeout-default: listener started");
    if (l.fd < 0) return;
    a.l = &l;
    a.stop = &stop;
    check(pthread_create(&th, NULL, silent_main, &a) == 0,
          "timeout-default: peer thread spawned");
    fd = zrt_net_connect(zs("127.0.0.1"), (uint16_t)l.port);
    check(fd >= 0, "timeout-default: connect");
    if (fd >= 0) {
        t0 = zrt_now_ns();
        check(zrt_net_recv(fd, buf, sizeof buf) == (int64_t)ZRT_ERR_NET_IO,
              "timeout-default: recv -> NetIo after the 5 s default timeout");
        elapsed = zrt_now_ns() - t0;
        check(elapsed >= 3000000000ull && elapsed <= 6000000000ull,
              "timeout-default: elapsed between 3 s and 6 s");
        (void)zrt_net_close(fd);
    }
    zrt_atomic_i32_store(&stop, 1);
    pthread_join(th, NULL);
    listener_stop(&l);
}

int main(void) {
    test_error_names();
    test_echo_roundtrip();
    test_large_transfer();
    test_connection_refused();
    test_invalid_arguments();
    test_eof();
    test_timeout_set();
    test_timeout_default();
    printf("zrt net tests: %d checks, %d failures\n", g_checks, g_failures);
    return g_failures == 0 ? 0 : 1;
}

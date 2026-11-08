/* test_zrt_http_epoll.c — M3-2 epoll HTTP reactor test (RFC-0011 + §10.2).
 *
 * Loopback-only, in-process server (runtime HTTP server on a worker thread):
 *   1. 1000 concurrent keep-alive connections with workers=4: one request per
 *      connection, all succeed (idle connections do not occupy workers);
 *   2. idle keep-alive connections do not stall a single worker;
 *   3. bounded request queue backpressure returns 503 under a burst with slow
 *      handlers;
 *   4. request size limits (413) are unchanged on the reactor path;
 *   5. graceful stop returns 0 and releases the port;
 *   6. ZRT_HTTP_LEGACY=1 still selects the blocking fallback (quick GET).
 *
 * Build & run:
 *   zig cc -std=c11 -O2 -Wall -Wextra -Werror -pthread runtime/zrt.c \
 *       runtime/test_zrt_http_epoll.c -I runtime -o /tmp/zrt_http_epoll_test
 *   /tmp/zrt_http_epoll_test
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
#include <sys/resource.h>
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

/* ------------------------------------------------------------------------- */
/* Server + client helpers                                                   */
/* ------------------------------------------------------------------------- */

static int test_handler(uint64_t req, uint64_t res, uint8_t *user) {
    zstr path = zrt_http_req_path(req);
    (void)user;
    if (path.len == 5u && memcmp(path.ptr, "/slow", 5u) == 0) {
        zrt_sleep_ns(2000000ull); /* 2 ms: fills the bounded request queue */
        (void)zrt_http_res_body(res, zs("slow"));
        return 0;
    }
    if (path.len == 6u && memcmp(path.ptr, "/hello", 6u) == 0) {
        (void)zrt_http_res_status(res, 200);
        (void)zrt_http_res_body(res, zs("hello"));
        return 0;
    }
    (void)zrt_http_res_status(res, 404);
    (void)zrt_http_res_body(res, zs("not found"));
    return 0;
}

typedef struct server_ctx {
    uint64_t srv;
    int port;
    int rc;
    pthread_t thread;
} server_ctx;

static void *server_run(void *arg) {
    server_ctx *s = (server_ctx *)arg;
    s->rc = zrt_http_server_run(s->srv, test_handler, NULL);
    return NULL;
}

static int server_start(server_ctx *s, size_t workers, size_t queue_cap) {
    s->srv = zrt_http_server_new(zs("127.0.0.1:0"), workers, queue_cap);
    if (s->srv == 0u) return 0;
    s->port = zrt_http_server_bound_port(s->srv);
    if (s->port <= 0) return 0;
    s->rc = -999;
    if (pthread_create(&s->thread, NULL, server_run, s) != 0) return 0;
    zrt_sleep_ns(20000000ull);
    return 1;
}

static void server_stop(server_ctx *s) {
    (void)zrt_http_server_stop(s->srv);
    pthread_join(s->thread, NULL);
    zrt_http_server_free(s->srv);
}

static int64_t client_connect(int port) {
    return zrt_net_connect(zs("127.0.0.1"), (uint16_t)port);
}

/* Read one response with Content-Length; returns body length or -1. */
static int64_t read_response(int64_t fd, char *resp, size_t cap, char *body, size_t body_cap) {
    size_t len = 0u;
    size_t hend = 0u;
    size_t i;
    size_t clen = 0u;
    int have_clen = 0;
    for (;;) {
        ssize_t n;
        if (len + 2u >= cap) return -1;
        n = zrt_net_recv(fd, (uint8_t *)resp + len, cap - len - 1u);
        if (n <= 0) return -1;
        len += (size_t)n;
        resp[len] = '\0';
        for (i = 0; i + 4u <= len; i++) {
            if (memcmp(resp + i, "\r\n\r\n", 4u) == 0) {
                hend = i + 4u;
                break;
            }
        }
        if (hend != 0u) break;
    }
    {
        const char *p = strstr(resp, "\r\nContent-Length: ");
        if (p != NULL) {
            clen = (size_t)strtoul(p + 18, NULL, 10);
            have_clen = 1;
        }
    }
    if (!have_clen) return -1;
    while (len < hend + clen) {
        ssize_t n;
        if (len + 2u >= cap) return -1;
        n = zrt_net_recv(fd, (uint8_t *)resp + len, cap - len - 1u);
        if (n <= 0) return -1;
        len += (size_t)n;
    }
    if (body != NULL && body_cap > 0u) {
        size_t take = clen < body_cap - 1u ? clen : body_cap - 1u;
        memcpy(body, resp + hend, take);
        body[take] = '\0';
    }
    return (int64_t)clen;
}

static int status_of(const char *resp) {
    if (strncmp(resp, "HTTP/1.", 7) != 0) return -1;
    return atoi(resp + 9);
}

static int send_get(int64_t fd, const char *path) {
    char req[192];
    int n = snprintf(req, sizeof req, "GET %s HTTP/1.1\r\nHost: localhost\r\n\r\n", path);
    if (n <= 0) return 0;
    return zrt_net_send(fd, (uint8_t *)req, (size_t)n) == (int64_t)n;
}

static int send_close(int64_t fd) {
    return zrt_net_close(fd) == 0;
}

/* ------------------------------------------------------------------------- */
/* Tests                                                                     */
/* ------------------------------------------------------------------------- */

/* 1000 concurrently-open keep-alive connections, one request each (sent as a
 * burst, so up to 1000 complete requests hit the bounded queue at once). */
static void test_1000_keepalive(void) {
    enum { N = 1000 };
    server_ctx srv;
    int64_t *fds = (int64_t *)malloc((size_t)N * sizeof(int64_t));
    int i;
    int connected = 0;
    int sent = 0;
    int ok200 = 0;
    int bad = 0;
    char resp[1024];
    char body[64];

    check(fds != NULL, "epoll: fd array allocated");
    if (fds == NULL) return;
    check(server_start(&srv, 4u, 4096u), "epoll: server started (4 workers, queue 4096, epoll default)");
    if (srv.srv == 0u) {
        free(fds);
        return;
    }
    for (i = 0; i < N; i++) {
        fds[i] = client_connect(srv.port);
        if (fds[i] < 0) break;
        connected += 1;
    }
    check(connected == N, "epoll: 1000 concurrent connections established");
    for (i = 0; i < connected; i++) {
        if (!send_get(fds[i], "/hello")) break;
        sent += 1;
    }
    check(sent == connected, "epoll: 1000 keep-alive requests sent");
    for (i = 0; i < connected; i++) {
        int64_t blen = read_response(fds[i], resp, sizeof resp, body, sizeof body);
        if (blen >= 0 && status_of(resp) == 200 && blen == 5 && memcmp(body, "hello", 5u) == 0) {
            ok200 += 1;
        } else {
            bad += 1;
        }
    }
    check(bad == 0 && ok200 == connected,
          "epoll: all 1000 keep-alive requests returned 200 hello");
    /* second round on the same 1000 connections proves keep-alive reuse */
    for (i = 0; i < connected; i++) (void)send_get(fds[i], "/hello");
    {
        int ok2 = 0;
        for (i = 0; i < connected; i++) {
            int64_t blen = read_response(fds[i], resp, sizeof resp, body, sizeof body);
            if (blen >= 0 && status_of(resp) == 200 && memcmp(body, "hello", 5u) == 0) ok2 += 1;
            (void)send_close(fds[i]);
        }
        check(ok2 == connected, "epoll: keep-alive connections reused for a second round");
    }
    check(zrt_http_server_errors(srv.srv) == 0u, "epoll: no server errors during 1000-connection run");
    check(zrt_http_server_requests(srv.srv) >= (uint64_t)(2 * connected),
          "epoll: request counter includes both rounds");
    server_stop(&srv);
    check(srv.rc == 0, "epoll: graceful stop returned 0");
    free(fds);
}

/* Idle keep-alive connections must not hold workers: with workers=1 and 200
 * idle connections open, a fresh request still answers quickly. */
static void test_idle_conns_do_not_block_workers(void) {
    enum { IDLE = 200 };
    server_ctx srv;
    int64_t idle[IDLE];
    int i;
    int opened = 0;
    int64_t fd;
    char resp[1024];
    uint64_t t0;
    uint64_t elapsed;

    check(server_start(&srv, 1u, 512u), "epoll idle: server started (1 worker)");
    if (srv.srv == 0u) return;
    for (i = 0; i < IDLE; i++) {
        idle[i] = client_connect(srv.port);
        if (idle[i] < 0) break;
        opened += 1;
    }
    check(opened == IDLE, "epoll idle: 200 idle keep-alive connections opened");
    fd = client_connect(srv.port);
    check(fd >= 0, "epoll idle: probe connection");
    if (fd >= 0) {
        t0 = zrt_now_ns();
        check(send_get(fd, "/hello"), "epoll idle: probe request sent");
        check(read_response(fd, resp, sizeof resp, NULL, 0u) == 5 &&
                  status_of(resp) == 200,
              "epoll idle: probe answered while idle connections are open");
        elapsed = zrt_now_ns() - t0;
        check(elapsed < 1000000000ull,
              "epoll idle: idle connections did not occupy the single worker");
        (void)send_close(fd);
    }
    for (i = 0; i < opened; i++) (void)send_close(idle[i]);
    check(zrt_http_server_errors(srv.srv) == 0u, "epoll idle: no server errors");
    server_stop(&srv);
    check(srv.rc == 0, "epoll idle: graceful stop returned 0");
}

/* Bounded request queue: a burst of /slow requests with one worker overflows
 * the queue; overflow connections get 503, the rest are served. */
static void test_queue_backpressure(void) {
    enum { N = 700 };
    server_ctx srv;
    int64_t *fds = (int64_t *)malloc((size_t)N * sizeof(int64_t));
    int i;
    int connected = 0;
    int sent = 0;
    int c503 = 0;
    int c200 = 0;
    int other = 0;
    char resp[1024];
    char body[64];

    check(fds != NULL, "epoll backpressure: fd array allocated");
    if (fds == NULL) return;
    check(server_start(&srv, 1u, 1u), "epoll backpressure: server started (1 worker, small queue)");
    if (srv.srv == 0u) {
        free(fds);
        return;
    }
    for (i = 0; i < N; i++) {
        fds[i] = client_connect(srv.port);
        if (fds[i] < 0) break;
        connected += 1;
    }
    check(connected == N, "epoll backpressure: 700 connections established");
    for (i = 0; i < connected; i++) {
        if (!send_get(fds[i], "/slow")) break;
        sent += 1;
    }
    check(sent == connected, "epoll backpressure: burst of slow requests sent");
    for (i = 0; i < connected; i++) {
        int64_t blen = read_response(fds[i], resp, sizeof resp, body, sizeof body);
        (void)body;
        if (blen >= 0 && status_of(resp) == 503) {
            c503 += 1;
        } else if (blen >= 0 && status_of(resp) == 200) {
            c200 += 1;
        } else {
            other += 1;
        }
        (void)send_close(fds[i]);
    }
    check(other == 0, "epoll backpressure: every client got a response");
    check(c503 > 0, "epoll backpressure: queue overflow returned 503");
    check(c200 > 0, "epoll backpressure: non-overflow requests were served");
    check(zrt_http_server_errors(srv.srv) > 0u,
          "epoll backpressure: overflow counted as server errors");
    server_stop(&srv);
    check(srv.rc == 0, "epoll backpressure: graceful stop returned 0");
    free(fds);
}

/* Request size limits are unchanged on the reactor path (413). */
static void test_body_limit(void) {
    server_ctx srv;
    int64_t fd;
    char req[256];
    char resp[1024];
    int n;

    check(server_start(&srv, 2u, 64u), "epoll 413: server started");
    if (srv.srv == 0u) return;
    fd = client_connect(srv.port);
    check(fd >= 0, "epoll 413: connected");
    if (fd >= 0) {
        n = snprintf(req, sizeof req,
                     "POST /echo HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n"
                     "Content-Length: 1048577\r\n\r\n");
        check(n > 0 && zrt_net_send(fd, (uint8_t *)req, (size_t)n) == (int64_t)n,
              "epoll 413: oversize Content-Length header sent");
        check(read_response(fd, resp, sizeof resp, NULL, 0u) == 0 &&
                  status_of(resp) == 413,
              "epoll 413: body > 1 MiB rejected with 413");
        (void)send_close(fd);
    }
    server_stop(&srv);
    check(srv.rc == 0, "epoll 413: graceful stop returned 0");
}

/* The blocking implementation remains available as a fallback. */
static void test_legacy_fallback(void) {
    server_ctx srv;
    int64_t fd;
    char resp[1024];
    char body[64];

    setenv("ZRT_HTTP_LEGACY", "1", 1);
    check(server_start(&srv, 1u, 8u), "legacy: server started with ZRT_HTTP_LEGACY=1");
    if (srv.srv != 0u) {
        fd = client_connect(srv.port);
        check(fd >= 0, "legacy: connected");
        if (fd >= 0) {
            check(send_get(fd, "/hello"), "legacy: request sent");
            check(read_response(fd, resp, sizeof resp, body, sizeof body) == 5 &&
                      status_of(resp) == 200 && memcmp(body, "hello", 5u) == 0,
                  "legacy: blocking fallback still serves requests");
            (void)send_close(fd);
        }
        server_stop(&srv);
        check(srv.rc == 0, "legacy: graceful stop returned 0");
    }
    unsetenv("ZRT_HTTP_LEGACY");
}

int main(void) {
    {
        struct rlimit rl;
        if (getrlimit(RLIMIT_NOFILE, &rl) == 0) {
            if (rl.rlim_cur < 8192u) {
                rl.rlim_cur = 8192u;
                if (rl.rlim_max != RLIM_INFINITY && rl.rlim_cur > rl.rlim_max) {
                    rl.rlim_cur = rl.rlim_max;
                }
                (void)setrlimit(RLIMIT_NOFILE, &rl);
            }
        }
    }
    test_1000_keepalive();
    test_idle_conns_do_not_block_workers();
    test_queue_backpressure();
    test_body_limit();
    test_legacy_fallback();
    printf("zrt http epoll tests: %d checks, %d failures\n", g_checks, g_failures);
    return g_failures == 0 ? 0 : 1;
}

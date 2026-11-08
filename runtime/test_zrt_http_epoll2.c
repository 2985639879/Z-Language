/* test_zrt_http_epoll2.c — M3-3 epoll HTTP reactor: non-blocking pending
 * responses (EPOLLOUT queue), env-tuned connection/timeout parameters and the
 * minimal streaming response API.
 *
 * Covers:
 *   1. a slow client (not reading a 4 MiB response) no longer occupies the
 *      single worker: another request is served immediately;
 *   2. a 1 MiB response is delivered intact (pending queue, partial sends);
 *   3. the per-connection pending limit (8 MiB wire) closes the connection and
 *      bumps the error counter instead of blocking;
 *   4. ZRT_HTTP_MAX_CONNS / ZRT_HTTP_IDLE_MS / ZRT_HTTP_WORKERS take effect;
 *   5. zrt_http_res_stream_begin/write/end basic path and the
 *      ZRT_ERR_HTTP_BACKPRESSURE overflow path.
 *
 * Build & run:
 *   zig cc -std=c11 -O2 -Wall -Wextra -Werror -pthread runtime/zrt.c \
 *       runtime/test_zrt_http_epoll2.c -I runtime -o /tmp/zrt_http_epoll2_test
 *   /tmp/zrt_http_epoll2_test
 */
#define _POSIX_C_SOURCE 200809L

#include "zrt.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <pthread.h>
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

static uint8_t pattern(size_t i) {
    return (uint8_t)((i * 131u + 7u) & 0xFFu);
}

/* ------------------------------------------------------------------------- */
/* Handler                                                                   */
/* ------------------------------------------------------------------------- */

static void set_big_body(uint64_t res, size_t n) {
    uint8_t *buf = (uint8_t *)malloc(n);
    size_t i;
    if (buf == NULL) {
        (void)zrt_http_res_status(res, 500);
        return;
    }
    for (i = 0; i < n; i++) buf[i] = pattern(i);
    (void)zrt_http_res_status(res, 200);
    (void)zrt_http_res_body(res, zstr_make(buf, n));
    free(buf);
}

static int test_handler(uint64_t req, uint64_t res, uint8_t *user) {
    zstr path = zrt_http_req_path(req);
    (void)user;
    if (path.len == 6u && memcmp(path.ptr, "/hello", 6u) == 0) {
        (void)zrt_http_res_status(res, 200);
        (void)zrt_http_res_body(res, zs("hello"));
        return 0;
    }
    if (path.len == 5u && memcmp(path.ptr, "/big1", 5u) == 0) {
        set_big_body(res, 1024u * 1024u);
        return 0;
    }
    if (path.len == 5u && memcmp(path.ptr, "/big4", 5u) == 0) {
        set_big_body(res, 4u * 1024u * 1024u);
        return 0;
    }
    if (path.len == 5u && memcmp(path.ptr, "/big9", 5u) == 0) {
        /* 8 MiB body + headers > 8 MiB pending limit: runtime must close. */
        set_big_body(res, 8u * 1024u * 1024u);
        return 0;
    }
    if (path.len == 7u && memcmp(path.ptr, "/stream", 7u) == 0) {
        static const char *parts[3] = {"abc", "def", "ghi"};
        int i;
        int32_t rc = zrt_http_res_stream_begin(res, 200, zs("text/plain"));
        if (rc != 0) return 1;
        for (i = 0; i < 3; i++) {
            if (zrt_http_res_stream_write(res, zs(parts[i])) != 0) return 1;
        }
        return zrt_http_res_stream_end(res) == 0 ? 0 : 1;
    }
    if (path.len == 11u && memcmp(path.ptr, "/streamover", 11u) == 0) {
        uint8_t chunk[4096];
        int32_t rc = zrt_http_res_stream_begin(res, 200, zs("application/octet-stream"));
        int i;
        memset(chunk, 0x5Au, sizeof chunk);
        if (rc != 0) return 1;
        rc = 0;
        for (i = 0; i < 4096; i++) {
            rc = zrt_http_res_stream_write(res, zstr_make(chunk, sizeof chunk));
            if (rc != 0) break;
        }
        (void)zrt_http_res_status(res, 507);
        (void)zrt_http_res_header(
            res, zs("X-Stream-Error"),
            zs(rc == (int32_t)ZRT_ERR_HTTP_BACKPRESSURE ? "backpressure" : "unexpected"));
        (void)zrt_http_res_stream_end(res);
        return 0;
    }
    (void)zrt_http_res_status(res, 404);
    (void)zrt_http_res_body(res, zs("not found"));
    return 0;
}

/* ------------------------------------------------------------------------- */
/* Server + client helpers                                                   */
/* ------------------------------------------------------------------------- */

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

static int send_get(int64_t fd, const char *path) {
    char req[192];
    int n = snprintf(req, sizeof req, "GET %s HTTP/1.1\r\nHost: localhost\r\n\r\n", path);
    if (n <= 0) return 0;
    return zrt_net_send(fd, (uint8_t *)req, (size_t)n) == (int64_t)n;
}

/* Read status line + headers (NUL-terminates head); returns status or -1.
 * `*buf_len` reports how many bytes are buffered in `head` (headers + maybe
 * body), so the body reader can consume leftover bytes. */
static int read_head(int64_t fd, char *head, size_t cap, size_t *head_len, size_t *buf_len) {
    size_t len = 0u;
    size_t i;
    for (;;) {
        ssize_t n;
        if (len + 2u >= cap) return -1;
        n = zrt_net_recv(fd, (uint8_t *)head + len, cap - len - 1u);
        if (n <= 0) return -1;
        len += (size_t)n;
        head[len] = '\0';
        for (i = 0; i + 4u <= len; i++) {
            if (memcmp(head + i, "\r\n\r\n", 4u) == 0) {
                *head_len = i + 4u;
                *buf_len = len;
                if (strncmp(head, "HTTP/1.", 7) != 0) return -1;
                return atoi(head + 9);
            }
        }
    }
}

static int find_content_length(const char *head, size_t *out) {
    const char *p = strstr(head, "\r\nContent-Length: ");
    if (p == NULL) return 0;
    *out = (size_t)strtoul(p + 18, NULL, 10);
    return 1;
}

/* Read exactly `n` body bytes, consuming any body bytes already buffered after
 * the headers in `head`. `buf` may be NULL to discard. */
static int read_body(int64_t fd, const char *head, size_t buf_len, size_t head_len,
                     size_t n, uint8_t *buf) {
    size_t have = buf_len > head_len ? buf_len - head_len : 0u;
    size_t got = 0u;
    if (have > n) have = n;
    if (buf != NULL && have > 0u) memcpy(buf, head + head_len, have);
    got = have;
    while (got < n) {
        ssize_t r;
        uint8_t tmp[16384];
        size_t want = n - got < sizeof tmp ? n - got : sizeof tmp;
        r = zrt_net_recv(fd, buf != NULL ? buf + got : tmp, want);
        if (r <= 0) return 0;
        got += (size_t)r;
    }
    return 1;
}

/* ------------------------------------------------------------------------- */
/* 1. slow client must not occupy the single worker                          */
/* ------------------------------------------------------------------------- */

static void test_slow_client_does_not_block_workers(void) {
    server_ctx srv;
    int64_t slow;
    int64_t probe;
    char head[2048];
    size_t hlen = 0u;
    size_t blen = 0u;
    size_t clen = 0u;
    uint64_t t0;
    uint64_t elapsed;
    uint8_t *body;
    size_t i;
    int ok;

    check(server_start(&srv, 1u, 512u), "slow: server started (1 worker)");
    if (srv.srv == 0u) return;
    slow = client_connect(srv.port);
    check(slow >= 0, "slow: slow client connected");
    if (slow >= 0) {
        check(send_get(slow, "/big4"), "slow: 4 MiB request sent (client does not read)");
        zrt_sleep_ns(200000000ull); /* let the reactor queue the pending output */
        probe = client_connect(srv.port);
        check(probe >= 0, "slow: probe connected while slow response is pending");
        if (probe >= 0) {
            t0 = zrt_now_ns();
            check(send_get(probe, "/hello"), "slow: probe request sent");
            check(read_head(probe, head, sizeof head, &hlen, &blen) == 200 && hlen > 0,
                  "slow: probe got 200 while slow client has pending output");
            check(find_content_length(head, &clen) && clen == 5u &&
                      read_body(probe, head, blen, hlen, 5u, NULL),
                  "slow: probe body received");
            elapsed = zrt_now_ns() - t0;
            check(elapsed < 2000000000ull,
                  "slow: probe served promptly (worker not blocked by slow send)");
            (void)zrt_net_close(probe);
        }
        /* now drain the slow response completely; verify the pattern */
        check(read_head(slow, head, sizeof head, &hlen, &blen) == 200,
              "slow: big response head");
        check(find_content_length(head, &clen) && clen == 4u * 1024u * 1024u,
              "slow: big response Content-Length is 4 MiB");
        body = (uint8_t *)malloc(clen);
        check(body != NULL, "slow: body buffer allocated");
        if (body != NULL) {
            ok = read_body(slow, head, blen, hlen, clen, body);
            check(ok, "slow: 4 MiB body fully received after draining");
            if (ok) {
                int same = 1;
                for (i = 0; i < clen; i += 4096u) {
                    if (body[i] != pattern(i)) {
                        same = 0;
                        break;
                    }
                }
                check(same, "slow: 4 MiB body pattern intact");
            }
            free(body);
        }
        (void)zrt_net_close(slow);
    }
    check(zrt_http_server_errors(srv.srv) == 0u, "slow: no server errors");
    server_stop(&srv);
    check(srv.rc == 0, "slow: graceful stop returned 0");
}

/* ------------------------------------------------------------------------- */
/* 2. 1 MiB response                                                         */
/* ------------------------------------------------------------------------- */

static void test_1mib_response(void) {
    server_ctx srv;
    int64_t fd;
    char head[2048];
    size_t hlen = 0u;
    size_t blen = 0u;
    size_t clen = 0u;
    uint8_t *body;
    size_t i;
    int ok;

    check(server_start(&srv, 4u, 512u), "1mib: server started");
    if (srv.srv == 0u) return;
    fd = client_connect(srv.port);
    check(fd >= 0, "1mib: connected");
    if (fd >= 0) {
        check(send_get(fd, "/big1"), "1mib: request sent");
        check(read_head(fd, head, sizeof head, &hlen, &blen) == 200, "1mib: status 200");
        check(find_content_length(head, &clen) && clen == 1024u * 1024u,
              "1mib: Content-Length == 1 MiB");
        body = (uint8_t *)malloc(clen);
        check(body != NULL, "1mib: body buffer allocated");
        if (body != NULL) {
            ok = read_body(fd, head, blen, hlen, clen, body);
            check(ok, "1mib: body fully received");
            if (ok) {
                int same = 1;
                for (i = 0; i < clen; i += 1024u) {
                    if (body[i] != pattern(i)) {
                        same = 0;
                        break;
                    }
                }
                check(same, "1mib: body pattern intact");
            }
            free(body);
        }
        (void)zrt_net_close(fd);
    }
    check(zrt_http_server_errors(srv.srv) == 0u, "1mib: no server errors");
    server_stop(&srv);
    check(srv.rc == 0, "1mib: graceful stop returned 0");
}

/* ------------------------------------------------------------------------- */
/* 3. pending queue limit closes the connection and bumps the error counter   */
/* ------------------------------------------------------------------------- */

static void test_pending_limit(void) {
    server_ctx srv;
    int64_t fd;
    char head[2048];
    size_t hlen = 0u;
    size_t blen = 0u;
    uint64_t errors_before;
    int r;

    check(server_start(&srv, 2u, 512u), "pending: server started");
    if (srv.srv == 0u) return;
    errors_before = zrt_http_server_errors(srv.srv);
    fd = client_connect(srv.port);
    check(fd >= 0, "pending: connected");
    if (fd >= 0) {
        check(send_get(fd, "/big9"), "pending: 8 MiB request sent");
        r = read_head(fd, head, sizeof head, &hlen, &blen);
        check(r < 0, "pending: connection closed instead of buffering > 8 MiB");
        (void)zrt_net_close(fd);
    }
    check(zrt_http_server_errors(srv.srv) > errors_before,
          "pending: oversized pending response counted as a server error");
    server_stop(&srv);
    check(srv.rc == 0, "pending: graceful stop returned 0");
}

/* ------------------------------------------------------------------------- */
/* 4. environment parameters                                                 */
/* ------------------------------------------------------------------------- */

static void test_env_max_conns(void) {
    server_ctx srv;
    int64_t fds[3];
    int i;
    int ok200 = 0;
    int closed = 0;
    char head[2048];
    size_t hlen = 0u;
    size_t blen = 0u;
    char body[16];

    setenv("ZRT_HTTP_MAX_CONNS", "2", 1);
    check(server_start(&srv, 1u, 64u), "env max_conns: server started");
    if (srv.srv != 0u) {
        for (i = 0; i < 3; i++) fds[i] = client_connect(srv.port);
        zrt_sleep_ns(100000000ull);
        for (i = 0; i < 3; i++) {
            if (fds[i] < 0) {
                closed += 1;
                continue;
            }
            if (!send_get(fds[i], "/hello")) {
                closed += 1;
                (void)zrt_net_close(fds[i]);
                continue;
            }
            if (read_head(fds[i], head, sizeof head, &hlen, &blen) == 200) {
                ok200 += 1;
                (void)read_body(fds[i], head, blen, hlen, 5u, (uint8_t *)body);
            } else {
                closed += 1;
            }
            (void)zrt_net_close(fds[i]);
        }
        check(ok200 == 2 && closed == 1,
              "env max_conns: ZRT_HTTP_MAX_CONNS=2 accepts 2 and rejects the 3rd");
        server_stop(&srv);
        check(srv.rc == 0, "env max_conns: graceful stop returned 0");
    }
    unsetenv("ZRT_HTTP_MAX_CONNS");
}

static void test_env_idle_timeout(void) {
    server_ctx srv;
    int64_t fd;
    uint8_t byte = 0u;
    int64_t r;

    setenv("ZRT_HTTP_IDLE_MS", "200", 1);
    check(server_start(&srv, 1u, 64u), "env idle: server started");
    if (srv.srv != 0u) {
        fd = client_connect(srv.port);
        check(fd >= 0, "env idle: connected");
        if (fd >= 0) {
            zrt_sleep_ns(700000000ull); /* > 200 ms idle timeout */
            r = zrt_net_recv(fd, &byte, 1u);
            check(r <= 0 || zrt_net_send(fd, (uint8_t *)"GET /hello HTTP/1.1\r\n\r\n", 18) < 0,
                  "env idle: idle connection closed after ZRT_HTTP_IDLE_MS");
            (void)zrt_net_close(fd);
        }
        server_stop(&srv);
        check(srv.rc == 0, "env idle: graceful stop returned 0");
    }
    unsetenv("ZRT_HTTP_IDLE_MS");
}

static void test_env_workers(void) {
    server_ctx srv;
    int64_t fds[8];
    char head[2048];
    size_t hlen = 0u;
    size_t blen = 0u;
    int i;
    int ok = 0;

    setenv("ZRT_HTTP_WORKERS", "1", 1);
    check(server_start(&srv, 8u, 512u), "env workers: server started (env=1)");
    if (srv.srv != 0u) {
        for (i = 0; i < 8; i++) {
            fds[i] = client_connect(srv.port);
            if (fds[i] >= 0) (void)send_get(fds[i], "/hello");
        }
        for (i = 0; i < 8; i++) {
            if (fds[i] >= 0 &&
                read_head(fds[i], head, sizeof head, &hlen, &blen) == 200) {
                ok += 1;
            }
            if (fds[i] >= 0) (void)zrt_net_close(fds[i]);
        }
        check(ok == 8, "env workers: ZRT_HTTP_WORKERS=1 still serves all requests");
        server_stop(&srv);
        check(srv.rc == 0, "env workers: graceful stop returned 0");
    }
    unsetenv("ZRT_HTTP_WORKERS");
}

/* ------------------------------------------------------------------------- */
/* 5. streaming API                                                          */
/* ------------------------------------------------------------------------- */

static void test_stream_basic(void) {
    server_ctx srv;
    int64_t fd;
    char head[2048];
    size_t hlen = 0u;
    size_t blen = 0u;
    size_t clen = 0u;
    char body[32];

    check(strcmp(zrt_error_name((uint32_t)ZRT_ERR_HTTP_BACKPRESSURE), "HttpBackpressure") == 0,
          "stream: error name HttpBackpressure");
    check(server_start(&srv, 2u, 64u), "stream: server started");
    if (srv.srv != 0u) {
        fd = client_connect(srv.port);
        check(fd >= 0, "stream: connected");
        if (fd >= 0) {
            check(send_get(fd, "/stream"), "stream: request sent");
            check(read_head(fd, head, sizeof head, &hlen, &blen) == 200, "stream: status 200");
            check(find_content_length(head, &clen) && clen == 9u,
                  "stream: Content-Length == 9");
            check(read_body(fd, head, blen, hlen, 9u, (uint8_t *)body) &&
                      memcmp(body, "abcdefghi", 9u) == 0,
                  "stream: concatenated chunks received");
            (void)zrt_net_close(fd);
        }
        fd = client_connect(srv.port);
        if (fd >= 0) {
            check(send_get(fd, "/streamover"), "stream over: request sent");
            check(read_head(fd, head, sizeof head, &hlen, &blen) == 507,
                  "stream over: overflow reported 507 by the handler");
            check(strstr(head, "X-Stream-Error: backpressure") != NULL,
                  "stream over: handler saw ZRT_ERR_HTTP_BACKPRESSURE");
            (void)zrt_net_close(fd);
        }
        server_stop(&srv);
        check(srv.rc == 0, "stream: graceful stop returned 0");
    }
}

int main(void) {
    {
        struct rlimit rl;
        if (getrlimit(RLIMIT_NOFILE, &rl) == 0 && rl.rlim_cur < 8192u) {
            rl.rlim_cur = 8192u;
            if (rl.rlim_max != RLIM_INFINITY && rl.rlim_cur > rl.rlim_max) {
                rl.rlim_cur = rl.rlim_max;
            }
            (void)setrlimit(RLIMIT_NOFILE, &rl);
        }
    }
    test_slow_client_does_not_block_workers();
    test_1mib_response();
    test_pending_limit();
    test_env_max_conns();
    test_env_idle_timeout();
    test_env_workers();
    test_stream_basic();
    printf("zrt http epoll2 tests: %d checks, %d failures\n", g_checks, g_failures);
    return g_failures == 0 ? 0 : 1;
}

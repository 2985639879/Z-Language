/* test_zrt_http_multi.c — M3-5 multi-reactor HTTP server test.
 *
 * Covers:
 *   1. ZRT_HTTP_REACTORS=2/4: 1000 concurrent keep-alive connections, one
 *      request each (sent as a burst) across all reactors -> all 200 OK;
 *   2. graceful stop joins all reactor/worker threads; stats reach
 *      live_conns==0, closed==accepted; repeated start/stop cycles leak no fds;
 *   3. single-reactor default unchanged (reactor_count==1, keep-alive works);
 *   4. ZRT_HTTP_REACTORS clamping (1..8) and invalid values.
 *
 * Build & run:
 *   zig cc -std=c11 -O2 -Wall -Wextra -Werror -pthread runtime/zrt.c \
 *       runtime/test_zrt_http_multi.c -I runtime -o /tmp/zrt_http_multi_test
 *   /tmp/zrt_http_multi_test
 */
#define _POSIX_C_SOURCE 200809L

#include "zrt.h"

#include <dirent.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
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
}

static int64_t client_connect(int port) {
    return zrt_net_connect(zs("127.0.0.1"), (uint16_t)port);
}

static int send_get(int64_t fd, const char *path) {
    char req[160];
    int n = snprintf(req, sizeof req, "GET %s HTTP/1.1\r\nHost: localhost\r\n\r\n", path);
    if (n <= 0) return 0;
    return zrt_net_send(fd, (uint8_t *)req, (size_t)n) == (int64_t)n;
}

/* Read one response (Content-Length framing); returns status or -1. */
static int read_response(int64_t fd, char *head, size_t cap, char *body, size_t body_cap) {
    size_t len = 0u;
    size_t hlen = 0u;
    size_t clen = 0u;
    size_t i;
    const char *p;
    for (;;) {
        ssize_t n;
        if (len + 2u >= cap) return -1;
        n = zrt_net_recv(fd, (uint8_t *)head + len, cap - len - 1u);
        if (n <= 0) return -1;
        len += (size_t)n;
        head[len] = '\0';
        for (i = 0; i + 4u <= len; i++) {
            if (memcmp(head + i, "\r\n\r\n", 4u) == 0) {
                hlen = i + 4u;
                break;
            }
        }
        if (hlen != 0u) break;
    }
    p = strstr(head, "\r\nContent-Length: ");
    if (p == NULL) return -1;
    clen = (size_t)strtoul(p + 18, NULL, 10);
    while (len < hlen + clen) {
        ssize_t n;
        if (len + 2u >= cap) return -1;
        n = zrt_net_recv(fd, (uint8_t *)head + len, cap - len - 1u);
        if (n <= 0) return -1;
        len += (size_t)n;
    }
    if (body != NULL && body_cap > 0u) {
        size_t take = clen < body_cap - 1u ? clen : body_cap - 1u;
        memcpy(body, head + hlen, take);
        body[take] = '\0';
    }
    if (strncmp(head, "HTTP/1.", 7) != 0) return -1;
    return atoi(head + 9);
}

static uint64_t wait_until(uint64_t (*fn)(uint64_t), uint64_t srv, uint64_t want,
                           int want_ge) {
    int i;
    uint64_t v = fn(srv);
    for (i = 0; i < 300; i++) {
        v = fn(srv);
        if (want_ge ? v >= want : v == want) return v;
        zrt_sleep_ns(10000000ull);
    }
    return v;
}

static uint64_t stat_live(uint64_t srv) { return zrt_http_server_live_conns(srv); }
static uint64_t stat_closed(uint64_t srv) { return zrt_http_server_closed(srv); }

static int count_open_fds(void) {
    DIR *d = opendir("/proc/self/fd");
    int n = 0;
    struct dirent *e;
    if (d == NULL) return -1;
    while ((e = readdir(d)) != NULL) {
        if (strcmp(e->d_name, ".") != 0 && strcmp(e->d_name, "..") != 0) n += 1;
    }
    (void)closedir(d);
    return n;
}

/* 1000 concurrent keep-alive connections over N reactors, one request each. */
static void test_multi_reactors(const char *env_value, uint64_t expect_reactors) {
    enum { N = 1000 };
    server_ctx srv;
    int64_t *fds;
    int i;
    int connected = 0;
    int sent = 0;
    int ok200 = 0;
    int bad = 0;
    char head[1024];
    char body[32];
    uint64_t accepted;

    setenv("ZRT_HTTP_REACTORS", env_value, 1);
    check(server_start(&srv, 4u, 4096u), "multi: server started");
    if (srv.srv == 0u) {
        unsetenv("ZRT_HTTP_REACTORS");
        return;
    }
    check(zrt_http_server_reactor_count(srv.srv) == expect_reactors,
          "multi: ZRT_HTTP_REACTORS maps to the expected reactor count");
    fds = (int64_t *)malloc((size_t)N * sizeof(int64_t));
    check(fds != NULL, "multi: fd array allocated");
    if (fds == NULL) {
        server_stop(&srv);
        zrt_http_server_free(srv.srv);
        unsetenv("ZRT_HTTP_REACTORS");
        return;
    }
    for (i = 0; i < N; i++) {
        fds[i] = client_connect(srv.port);
        if (fds[i] < 0) break;
        connected += 1;
    }
    check(connected == N, "multi: 1000 concurrent connections established");
    (void)wait_until(stat_live, srv.srv, (uint64_t)connected, 1);
    check(zrt_http_server_live_conns(srv.srv) == (uint64_t)connected,
          "multi: live_conns matches the accepted connections");
    accepted = zrt_http_server_accepted(srv.srv);
    check(accepted >= (uint64_t)connected, "multi: accepted counter updated");
    for (i = 0; i < connected; i++) {
        if (!send_get(fds[i], "/hello")) break;
        sent += 1;
    }
    check(sent == connected, "multi: burst of 1000 keep-alive requests sent");
    for (i = 0; i < connected; i++) {
        int st = read_response(fds[i], head, sizeof head, body, sizeof body);
        if (st == 200 && strcmp(body, "hello") == 0) {
            ok200 += 1;
        } else {
            bad += 1;
        }
    }
    check(bad == 0 && ok200 == connected,
          "multi: all 1000 requests across reactors returned 200 hello");
    /* keep-alive reuse on the same connections (second round) */
    for (i = 0; i < connected; i++) (void)send_get(fds[i], "/hello");
    {
        int ok2 = 0;
        for (i = 0; i < connected; i++) {
            if (read_response(fds[i], head, sizeof head, body, sizeof body) == 200) ok2 += 1;
        }
        check(ok2 == connected, "multi: keep-alive connections reused for a second round");
    }
    check(zrt_http_server_requests(srv.srv) >= (uint64_t)(2 * connected),
          "multi: requests counter includes both rounds");
    check(zrt_http_server_queue_rejects(srv.srv) == 0u,
          "multi: no request-queue 503s in the 1000-connection burst");
    for (i = 0; i < connected; i++) (void)zrt_net_close(fds[i]);
    free(fds);
    (void)wait_until(stat_live, srv.srv, 0u, 0);
    check(zrt_http_server_live_conns(srv.srv) == 0u,
          "multi: live_conns returns to 0 after clients close");
    (void)wait_until(stat_closed, srv.srv, (uint64_t)connected, 1);
    check(zrt_http_server_closed(srv.srv) >= (uint64_t)connected,
          "multi: closed counter tracks connection teardown");
    check(zrt_http_server_errors(srv.srv) == 0u, "multi: no server errors");
    server_stop(&srv);
    check(srv.rc == 0, "multi: graceful stop returned 0");
    check(zrt_http_server_live_conns(srv.srv) == 0u,
          "multi: no live connections after graceful stop");
    zrt_http_server_free(srv.srv);
    unsetenv("ZRT_HTTP_REACTORS");
}

/* Repeated start/stop cycles with reactors=2 must not leak fds/threads. */
static void test_stop_no_leak(void) {
    int baseline;
    int cycle;
    int base_checked = 0;

    setenv("ZRT_HTTP_REACTORS", "2", 1);
    for (cycle = 0; cycle < 3; cycle++) {
        server_ctx srv;
        int64_t fds[100];
        int i;
        int ok = 0;
        char head[1024];
        char body[32];

        check(server_start(&srv, 2u, 512u), "leak: server started");
        if (srv.srv == 0u) break;
        check(zrt_http_server_reactor_count(srv.srv) == 2u,
              "leak: two reactors active");
        for (i = 0; i < 100; i++) {
            fds[i] = client_connect(srv.port);
            if (fds[i] >= 0) (void)send_get(fds[i], "/hello");
        }
        for (i = 0; i < 100; i++) {
            if (fds[i] >= 0 &&
                read_response(fds[i], head, sizeof head, body, sizeof body) == 200) {
                ok += 1;
            }
            if (fds[i] >= 0) (void)zrt_net_close(fds[i]);
        }
        check(ok == 100, "leak: 100 keep-alive round trips served");
        (void)wait_until(stat_live, srv.srv, 0u, 0);
        check(zrt_http_server_live_conns(srv.srv) == 0u,
              "leak: live_conns 0 before stop");
        server_stop(&srv);
        check(srv.rc == 0, "leak: graceful stop returned 0");
        zrt_http_server_free(srv.srv);
        if (!base_checked) {
            baseline = count_open_fds();
            check(baseline > 0, "leak: fd baseline measured");
            base_checked = 1;
        } else {
            int now = count_open_fds();
            check(now == baseline, "leak: no fd leak after start/stop cycle");
        }
    }
    unsetenv("ZRT_HTTP_REACTORS");
}

/* Single-reactor default must behave exactly as before. */
static void test_single_reactor_default(void) {
    server_ctx srv;
    int64_t fds[200];
    int i;
    int ok = 0;
    char head[1024];
    char body[32];

    unsetenv("ZRT_HTTP_REACTORS");
    check(server_start(&srv, 4u, 1024u), "single: server started");
    if (srv.srv == 0u) return;
    check(zrt_http_server_reactor_count(srv.srv) == 1u,
          "single: default reactor count is 1");
    for (i = 0; i < 200; i++) {
        fds[i] = client_connect(srv.port);
        if (fds[i] >= 0) (void)send_get(fds[i], "/hello");
    }
    for (i = 0; i < 200; i++) {
        if (fds[i] >= 0 &&
            read_response(fds[i], head, sizeof head, body, sizeof body) == 200) {
            ok += 1;
        }
        if (fds[i] >= 0) (void)zrt_net_close(fds[i]);
    }
    check(ok == 200, "single: keep-alive round trips still served");
    check(zrt_http_server_reactor_count(srv.srv) == 1u,
          "single: reactor count unchanged after serving");
    server_stop(&srv);
    check(srv.rc == 0, "single: graceful stop returned 0");
    zrt_http_server_free(srv.srv);
}

/* ZRT_HTTP_REACTORS clamping and invalid values. */
static void test_env_clamp(void) {
    static const struct {
        const char *value;
        uint64_t expect;
    } cases[] = {
        {"1", 1u},
        {"3", 3u},
        {"99", 8u},  /* clamp to max */
        {"0", 1u},   /* clamp to min */
        {"abc", 1u}, /* invalid -> default */
    };
    size_t i;
    for (i = 0; i < sizeof cases / sizeof cases[0]; i++) {
        server_ctx srv;
        setenv("ZRT_HTTP_REACTORS", cases[i].value, 1);
        if (!server_start(&srv, 1u, 64u)) {
            check(0, "clamp: server started");
            unsetenv("ZRT_HTTP_REACTORS");
            continue;
        }
        check(zrt_http_server_reactor_count(srv.srv) == cases[i].expect,
              "clamp: ZRT_HTTP_REACTORS clamped/parsed as expected");
        server_stop(&srv);
        check(srv.rc == 0, "clamp: graceful stop returned 0");
        zrt_http_server_free(srv.srv);
        unsetenv("ZRT_HTTP_REACTORS");
    }
}

int main(void) {
    {
        struct rlimit rl;
        if (getrlimit(RLIMIT_NOFILE, &rl) == 0 && rl.rlim_cur < 16384u) {
            rl.rlim_cur = 16384u;
            if (rl.rlim_max != RLIM_INFINITY && rl.rlim_cur > rl.rlim_max) {
                rl.rlim_cur = rl.rlim_max;
            }
            (void)setrlimit(RLIMIT_NOFILE, &rl);
        }
    }
    test_multi_reactors("2", 2u);
    test_multi_reactors("4", 4u);
    test_stop_no_leak();
    test_single_reactor_default();
    test_env_clamp();
    printf("zrt http multi tests: %d checks, %d failures\n", g_checks, g_failures);
    return g_failures == 0 ? 0 : 1;
}

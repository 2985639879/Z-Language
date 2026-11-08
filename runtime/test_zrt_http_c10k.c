/* test_zrt_http_c10k.c — M3-13 multi-connection capacity test (10k target).
 *
 * Opens N simultaneous non-blocking TCP keep-alive connections to an in-process
 * epoll-reactor HTTP server, sends one GET /hello per connection, verifies all
 * responses are 200 "hello", reports real N / timings / peak fd / peak RSS, and
 * checks counters, graceful stop and fd leaks.
 *
 * Default (CI quick): N = 2000.
 * Full manual run:   ZRT_TEST_C10K=1 ./zrt_http_c10k_test   (N = 10000)
 *
 * The test raises RLIMIT_NOFILE itself (needs ~2N fds: client + server), sets
 * ZRT_HTTP_IDLE_MS=60000 so idle keep-alive connections survive the open/load
 * phase, and forces ZRT_HTTP_MAX_CONNS high enough for N. The server uses the
 * default single reactor (ZRT_HTTP_REACTORS unset), workers=4 and queue_cap
 * 2048 (runtime request queue clamps to 16384, so the 10k burst is queued
 * without 503).
 *
 * Build & run:
 *   zig cc -std=c11 -O2 -Wall -Wextra -Werror -pthread runtime/zrt.c \
 *       runtime/test_zrt_http_c10k.c -I runtime -o /tmp/zrt_http_c10k_test
 *   /tmp/zrt_http_c10k_test                  # quick 2000
 *   ZRT_TEST_C10K=1 /tmp/zrt_http_c10k_test  # full 10000
 */
#define _POSIX_C_SOURCE 200809L

#include "zrt.h"

#include <arpa/inet.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/socket.h>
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
/* /proc helpers                                                             */
/* ------------------------------------------------------------------------- */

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

/* VmHWM (peak RSS) in KiB, -1 when unavailable. */
static long peak_rss_kb(void) {
    FILE *f = fopen("/proc/self/status", "r");
    char line[256];
    long out = -1;
    if (f == NULL) return -1;
    while (fgets(line, sizeof line, f) != NULL) {
        if (strncmp(line, "VmHWM:", 6) == 0) {
            long v = 0;
            if (sscanf(line + 6, "%ld", &v) == 1) out = v;
            break;
        }
    }
    (void)fclose(f);
    return out;
}

/* ------------------------------------------------------------------------- */
/* Server                                                                    */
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

static int server_start(server_ctx *s) {
    s->srv = zrt_http_server_new(zs("127.0.0.1:0"), 4u, 2048u);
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

/* ------------------------------------------------------------------------- */
/* Non-blocking clients                                                      */
/* ------------------------------------------------------------------------- */

typedef struct c10k_client {
    int fd;
    int connected;
    int failed;
    int request_off;
    int response_done;
    int response_ok;
    size_t read_len;
    size_t header_len;
    size_t content_len;
    char buf[512];
} c10k_client;

static const char REQUEST[] = "GET /hello HTTP/1.1\r\nHost: localhost\r\n\r\n";
#define REQUEST_LEN (sizeof(REQUEST) - 1u)

static int client_socket(void) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    int flags;
    if (fd < 0) return -1;
    flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) != 0) {
        (void)close(fd);
        return -1;
    }
    return fd;
}

static int client_start_connect(c10k_client *c, const struct sockaddr_in *addr) {
    c->fd = client_socket();
    if (c->fd < 0) return 0;
    if (connect(c->fd, (const struct sockaddr *)addr, sizeof *addr) == 0) {
        c->connected = 1;
        return 1;
    }
    if (errno == EINPROGRESS) return 1;
    (void)close(c->fd);
    c->fd = -1;
    return 0;
}

/* Complete non-blocking connects; retries transient failures (backlog/SYN
 * drops). Returns connected count and stores final failures. */
static int client_connect_all(c10k_client *c, int n, const struct sockaddr_in *addr,
                              uint64_t timeout_ns, int *out_failed) {
    struct pollfd *pfd = (struct pollfd *)malloc((size_t)n * sizeof *pfd);
    int *owner = (int *)malloc((size_t)n * sizeof *owner);
    uint64_t deadline = zrt_now_ns() + timeout_ns;
    int connected = 0;
    int attempt;
    if (pfd == NULL || owner == NULL) {
        free(pfd);
        free(owner);
        *out_failed = n;
        return 0;
    }
    for (attempt = 0; attempt < 8; attempt++) {
        int pending = 0;
        int i;
        int still;
        for (i = 0; i < n; i++) {
            if (c[i].connected) continue;
            if (c[i].fd >= 0) {
                (void)close(c[i].fd);
                c[i].fd = -1;
            }
            c[i].failed = 0;
            if (!client_start_connect(&c[i], addr)) {
                c[i].failed = 1;
                continue;
            }
            if (c[i].connected) continue;
            pfd[pending].fd = c[i].fd;
            pfd[pending].events = POLLOUT;
            pfd[pending].revents = 0;
            owner[pending] = i;
            pending += 1;
        }
        if (pending == 0) break;
        while (pending > 0 && zrt_now_ns() < deadline) {
            int pr = poll(pfd, (nfds_t)pending, 200);
            int j;
            if (pr < 0) {
                if (errno == EINTR) continue;
                break;
            }
            still = 0;
            for (j = 0; j < pending; j++) {
                int err = 0;
                socklen_t elen = (socklen_t)sizeof err;
                if (pfd[j].revents == 0) {
                    pfd[still] = pfd[j];
                    owner[still] = owner[j];
                    still += 1;
                    continue;
                }
                if (getsockopt(pfd[j].fd, SOL_SOCKET, SO_ERROR, &err, &elen) != 0) err = errno;
                if (err == 0) {
                    c[owner[j]].connected = 1;
                } else {
                    (void)close(pfd[j].fd);
                    c[owner[j]].fd = -1;
                    c[owner[j]].failed = 1;
                }
            }
            pending = still;
        }
        connected = 0;
        for (i = 0; i < n; i++) connected += c[i].connected;
        if (connected == n || zrt_now_ns() >= deadline) break;
        zrt_sleep_ns(20000000ull); /* retry transient backlog drops */
    }
    free(pfd);
    free(owner);
    *out_failed = n - connected;
    return connected;
}

/* Send one request per connected client (non-blocking, poll on EAGAIN). */
static int client_send_all(c10k_client *c, int n, uint64_t timeout_ns) {
    struct pollfd *pfd = (struct pollfd *)malloc((size_t)n * sizeof *pfd);
    int *owner = (int *)malloc((size_t)n * sizeof *owner);
    uint64_t deadline = zrt_now_ns() + timeout_ns;
    int sent = 0;
    int i;
    if (pfd == NULL || owner == NULL) {
        free(pfd);
        free(owner);
        return 0;
    }
    for (i = 0; i < n; i++) c[i].request_off = 0;
    for (;;) {
        int pending = 0;
        for (i = 0; i < n; i++) {
            if (!c[i].connected || c[i].failed || c[i].request_off >= (int)REQUEST_LEN) continue;
            pfd[pending].fd = c[i].fd;
            pfd[pending].events = POLLOUT;
            pfd[pending].revents = 0;
            owner[pending] = i;
            pending += 1;
        }
        if (pending == 0 || zrt_now_ns() >= deadline) break;
        {
            int pr = poll(pfd, (nfds_t)pending, 200);
            if (pr < 0) {
                if (errno == EINTR) continue;
                break;
            }
        }
        for (i = 0; i < pending; i++) {
            if (pfd[i].revents == 0) continue;
            {
                int idx = owner[i];
                ssize_t w = send(c[idx].fd, REQUEST + c[idx].request_off,
                                 REQUEST_LEN - (size_t)c[idx].request_off,
                                 MSG_NOSIGNAL | MSG_DONTWAIT);
                if (w > 0) {
                    c[idx].request_off += (int)w;
                } else if (w < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                    c[idx].failed = 1;
                }
            }
        }
    }
    for (i = 0; i < n; i++) sent += (c[i].request_off == (int)REQUEST_LEN);
    free(pfd);
    free(owner);
    return sent;
}

static void client_parse(c10k_client *c) {
    size_t i;
    if (c->header_len == 0u) {
        for (i = 0; i + 4u <= c->read_len; i++) {
            if (memcmp(c->buf + i, "\r\n\r\n", 4u) == 0) {
                c->header_len = i + 4u;
                break;
            }
        }
        if (c->header_len == 0u) return;
        {
            const char *p = strstr(c->buf, "\r\nContent-Length: ");
            if (p == NULL) {
                c->response_done = 1;
                c->response_ok = 0;
                return;
            }
            c->content_len = (size_t)strtoul(p + 18, NULL, 10);
        }
    }
    if (c->read_len >= c->header_len + c->content_len) {
        int status = (strncmp(c->buf, "HTTP/1.", 7) == 0) ? atoi(c->buf + 9) : -1;
        c->response_done = 1;
        c->response_ok = status == 200 && c->content_len == 5u &&
                         memcmp(c->buf + c->header_len, "hello", 5u) == 0;
    }
}

/* Read one response per connected client; returns ok count. */
static int client_read_all(c10k_client *c, int n, uint64_t timeout_ns) {
    struct pollfd *pfd = (struct pollfd *)malloc((size_t)n * sizeof *pfd);
    int *owner = (int *)malloc((size_t)n * sizeof *owner);
    uint64_t deadline = zrt_now_ns() + timeout_ns;
    int ok = 0;
    int i;
    if (pfd == NULL || owner == NULL) {
        free(pfd);
        free(owner);
        return 0;
    }
    for (;;) {
        int pending = 0;
        int done = 0;
        for (i = 0; i < n; i++) {
            if (!c[i].connected || c[i].failed) continue;
            if (c[i].response_done) {
                done += 1;
                continue;
            }
            pfd[pending].fd = c[i].fd;
            pfd[pending].events = POLLIN;
            pfd[pending].revents = 0;
            owner[pending] = i;
            pending += 1;
        }
        if (pending == 0 || zrt_now_ns() >= deadline) break;
        {
            int pr = poll(pfd, (nfds_t)pending, 200);
            if (pr < 0) {
                if (errno == EINTR) continue;
                break;
            }
        }
        for (i = 0; i < pending; i++) {
            if (pfd[i].revents == 0) continue;
            {
                int idx = owner[i];
                ssize_t r;
                if (c[idx].read_len >= sizeof c[idx].buf) {
                    c[idx].response_done = 1;
                    c[idx].response_ok = 0;
                    continue;
                }
                r = recv(c[idx].fd, c[idx].buf + c[idx].read_len,
                         sizeof c[idx].buf - c[idx].read_len, MSG_DONTWAIT);
                if (r > 0) {
                    c[idx].read_len += (size_t)r;
                    client_parse(&c[idx]);
                } else if (r == 0) {
                    c[idx].response_done = 1;
                    c[idx].response_ok = 0;
                } else if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                    c[idx].response_done = 1;
                    c[idx].response_ok = 0;
                }
            }
        }
        (void)done;
    }
    for (i = 0; i < n; i++) ok += (c[i].response_done && c[i].response_ok);
    free(pfd);
    free(owner);
    return ok;
}

/* ------------------------------------------------------------------------- */
/* main                                                                      */
/* ------------------------------------------------------------------------- */

static uint64_t live_wait(uint64_t srv, uint64_t want, int want_ge, uint64_t timeout_ns) {
    uint64_t deadline = zrt_now_ns() + timeout_ns;
    uint64_t v = zrt_http_server_live_conns(srv);
    while (zrt_now_ns() < deadline) {
        v = zrt_http_server_live_conns(srv);
        if (want_ge ? v >= want : v == want) return v;
        zrt_sleep_ns(10000000ull);
    }
    return v;
}

int main(void) {
    const int full = getenv("ZRT_TEST_C10K") != NULL && strcmp(getenv("ZRT_TEST_C10K"), "1") == 0;
    const int n = full ? 10000 : 2000;
    const uint64_t timeout = 60000000000ull; /* 60 s for connect/read phases */
    server_ctx srv;
    c10k_client *clients;
    struct sockaddr_in addr;
    struct rlimit rl;
    uint64_t need_fd = (uint64_t)n * 2u + 4096u;
    int baseline_fds;
    int peak_fds = -1;
    long rss_kb = -1;
    int connected = 0;
    int failed = 0;
    int sent = 0;
    int ok = 0;
    uint64_t t0;
    uint64_t t_connect;
    uint64_t t_send;
    uint64_t t_read;
    uint64_t elapsed_ms;
    int i;

    printf("c10k: n=%d (full=%d)\n", n, full);

    /* fd limit: client + server sockets live in the same process. */
    if (getrlimit(RLIMIT_NOFILE, &rl) == 0) {
        rlim_t want = (rlim_t)need_fd;
        if (rl.rlim_max != RLIM_INFINITY && want > rl.rlim_max) want = rl.rlim_max;
        if (rl.rlim_cur < want) {
            rl.rlim_cur = want;
            (void)setrlimit(RLIMIT_NOFILE, &rl);
        }
        (void)getrlimit(RLIMIT_NOFILE, &rl);
        check((uint64_t)rl.rlim_cur >= (uint64_t)n * 2u + 1024u,
              "c10k: RLIMIT_NOFILE supports client+server sockets");
        printf("c10k: rlimit_nofile cur=%llu max=%llu\n", (unsigned long long)rl.rlim_cur,
               rl.rlim_max == RLIM_INFINITY ? 0ull : (unsigned long long)rl.rlim_max);
    }

    unsetenv("ZRT_HTTP_REACTORS"); /* default single reactor */
    setenv("ZRT_HTTP_MAX_CONNS", "131072", 1);
    setenv("ZRT_HTTP_IDLE_MS", "60000", 1);

    baseline_fds = count_open_fds();
    check(baseline_fds > 0, "c10k: fd baseline measured");

    check(server_start(&srv), "c10k: server started (workers=4, queue=2048)");
    if (srv.srv == 0u) return 1;
    check(zrt_http_server_reactor_count(srv.srv) == 1u, "c10k: single reactor (default)");

    clients = (c10k_client *)calloc((size_t)n, sizeof *clients);
    check(clients != NULL, "c10k: client array allocated");
    if (clients == NULL) return 1;
    for (i = 0; i < n; i++) clients[i].fd = -1;

    memset(&addr, 0, sizeof addr);
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)srv.port);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    t0 = zrt_now_ns();
    connected = client_connect_all(clients, n, &addr, timeout, &failed);
    t_connect = zrt_now_ns() - t0;
    check(connected == n, "c10k: all non-blocking connects completed");
    if (connected == n) {
        (void)live_wait(srv.srv, (uint64_t)n, 1, 5000000000ull);
    }
    check(zrt_http_server_live_conns(srv.srv) == (uint64_t)connected,
          "c10k: live_conns equals connected clients");
    check(zrt_http_server_accepted(srv.srv) >= (uint64_t)connected,
          "c10k: accepted counter covers the connections");

    peak_fds = count_open_fds();
    rss_kb = peak_rss_kb();
    check(peak_fds >= 2 * connected + 3, "c10k: peak fd reflects client+server sockets");

    t0 = zrt_now_ns();
    sent = client_send_all(clients, n, timeout);
    t_send = zrt_now_ns() - t0;
    check(sent == connected, "c10k: one GET sent on every connection");

    t0 = zrt_now_ns();
    ok = client_read_all(clients, n, timeout);
    t_read = zrt_now_ns() - t0;
    check(ok == connected, "c10k: every response was 200 hello");
    check(zrt_http_server_requests(srv.srv) >= (uint64_t)connected,
          "c10k: requests counter covers the load");
    check(zrt_http_server_queue_rejects(srv.srv) == 0u,
          "c10k: request queue did not overflow (no 503)");
    check(zrt_http_server_errors(srv.srv) == 0u, "c10k: no server errors during load");

    for (i = 0; i < n; i++) {
        if (clients[i].fd >= 0) {
            (void)close(clients[i].fd);
            clients[i].fd = -1;
        }
    }
    (void)live_wait(srv.srv, 0u, 0, 5000000000ull);
    check(zrt_http_server_live_conns(srv.srv) == 0u,
          "c10k: live_conns returns to 0 after clients close");
    check(zrt_http_server_closed(srv.srv) >= (uint64_t)connected,
          "c10k: closed counter tracks teardown");

    server_stop(&srv);
    check(srv.rc == 0, "c10k: graceful stop returned 0");
    check(zrt_http_server_live_conns(srv.srv) == 0u, "c10k: no live conns after stop");
    zrt_http_server_free(srv.srv);
    free(clients);

    {
        int after_fds = count_open_fds();
        check(after_fds == baseline_fds, "c10k: no fd leak after stop/free");
        if (after_fds != baseline_fds) {
            printf("c10k: fd baseline=%d after=%d (delta=%d)\n", baseline_fds, after_fds,
                   after_fds - baseline_fds);
        }
    }

    elapsed_ms = (t_connect + t_send + t_read) / 1000000ull;
    printf("c10k: n=%d connected=%d ok=%d failed=%d sent=%d peak_fd=%d rss_peak_kb=%ld "
           "connect_ms=%llu send_ms=%llu read_ms=%llu total_ms=%llu\n",
           n, connected, ok, failed, sent, peak_fds, rss_kb,
           (unsigned long long)(t_connect / 1000000ull),
           (unsigned long long)(t_send / 1000000ull),
           (unsigned long long)(t_read / 1000000ull),
           (unsigned long long)elapsed_ms);
    printf("zrt http c10k tests: %d checks, %d failures\n", g_checks, g_failures);
    return g_failures == 0 ? 0 : 1;
}

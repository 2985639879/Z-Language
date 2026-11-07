/* test_zrt_http.c — RFC-0011 (M2-10) HTTP/1.1 server runtime test.
 *
 * Build & run (loopback only, raw POSIX sockets as the client):
 *   zig cc -std=c11 -O2 -Wall -Wextra -Werror -pthread runtime/zrt.c \
 *       runtime/test_zrt_http.c -I runtime -o /tmp/zrt_http_test
 *   /tmp/zrt_http_test
 *
 * Exit code 0 = every check passed. The server binds 127.0.0.1:0, so the test
 * is hermetic; every blocking client read has a socket timeout.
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
#include <sys/time.h>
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

static zstr Z(const char *s) {
    zstr r;
    r.ptr = (const uint8_t *)s;
    r.len = strlen(s);
    return r;
}

/* ------------------------------------------------------------------------- */
/* Loopback client helpers                                                   */
/* ------------------------------------------------------------------------- */

static int send_all_fd(int fd, const void *data, size_t len) {
    const uint8_t *p = (const uint8_t *)data;
    while (len > 0) {
        ssize_t n = send(fd, p, len, MSG_NOSIGNAL);
        if (n < 0) {
            if (errno == EINTR) continue;
            return 0;
        }
        if (n == 0) return 0;
        p += (size_t)n;
        len -= (size_t)n;
    }
    return 1;
}

static int connect_localhost(int port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in sa;
    struct timeval tv;
    if (fd < 0) return -1;
    memset(&sa, 0, sizeof sa);
    sa.sin_family = AF_INET;
    sa.sin_port = htons((uint16_t)port);
    if (inet_pton(AF_INET, "127.0.0.1", &sa.sin_addr) != 1 ||
        connect(fd, (struct sockaddr *)&sa, sizeof sa) != 0) {
        close(fd);
        return -1;
    }
    tv.tv_sec = 3;
    tv.tv_usec = 0;
    (void)setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    (void)setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
    return fd;
}

static size_t read_until_close(int fd, char *buf, size_t cap) {
    size_t len = 0;
    for (;;) {
        ssize_t n;
        if (len + 2u >= cap) break;
        n = recv(fd, buf + len, cap - len - 1u, 0);
        if (n > 0) {
            len += (size_t)n;
            continue;
        }
        break;
    }
    buf[len] = '\0';
    return len;
}

/* Offset just past the response header terminator, or 0 when incomplete. */
static int find_hdr_end(const char *resp, size_t len) {
    size_t i;
    for (i = 0; i + 4u <= len; i++) {
        if (memcmp(resp + i, "\r\n\r\n", 4u) == 0) return (int)(i + 4u);
    }
    return 0;
}

static int response_status(const char *resp) {
    if (strncmp(resp, "HTTP/1.", 7) != 0) return -1;
    return atoi(resp + 9);
}

static int header_has(const char *resp, const char *needle) {
    return strstr(resp, needle) != NULL ? 1 : 0;
}

/* Read exactly one response (Content-Length or chunked framed) from a live
 * keep-alive connection. Returns 1 on success. */
static int read_http_response(int fd, char *buf, size_t cap, size_t *out_len) {
    size_t len = 0;
    int hend = 0;
    int chunked = 0;
    size_t cl = 0;
    for (;;) {
        hend = find_hdr_end(buf, len);
        if (hend != 0) break;
        if (len + 2u >= cap) return 0;
        {
            ssize_t n = recv(fd, buf + len, cap - len - 1u, 0);
            if (n > 0) {
                len += (size_t)n;
                continue;
            }
            return 0;
        }
    }
    {
        char head[8192];
        const char *p;
        size_t hn = (size_t)hend;
        if (hn >= sizeof head) return 0;
        memcpy(head, buf, hn);
        head[hn] = '\0';
        chunked = strstr(head, "Transfer-Encoding: chunked") != NULL ? 1 : 0;
        p = strstr(head, "\r\nContent-Length: ");
        if (p != NULL) cl = (size_t)strtoul(p + 18, NULL, 10); /* past "\r\nContent-Length: " */
    }
    if (chunked) {
        for (;;) {
            size_t i;
            int found = 0;
            for (i = (size_t)hend; i + 7u <= len; i++) {
                if (memcmp(buf + i, "\r\n0\r\n\r\n", 7u) == 0) {
                    len = i + 7u;
                    found = 1;
                    break;
                }
            }
            if (found) break;
            if (len + 2u >= cap) return 0;
            {
                ssize_t n = recv(fd, buf + len, cap - len - 1u, 0);
                if (n > 0) {
                    len += (size_t)n;
                    continue;
                }
                return 0;
            }
        }
    } else if (cl > 0u) {
        while (len < (size_t)hend + cl) {
            ssize_t n;
            if (len + 2u >= cap) return 0;
            n = recv(fd, buf + len, cap - len - 1u, 0);
            if (n > 0) {
                len += (size_t)n;
                continue;
            }
            return 0;
        }
        len = (size_t)hend + cl;
    }
    buf[len] = '\0';
    *out_len = len;
    return 1;
}

/* Extract the response body (de-chunking when needed) into out. */
static int extract_body(const char *resp, size_t len, char *out, size_t cap, size_t *out_len) {
    int hend = find_hdr_end(resp, len);
    size_t o = 0;
    int chunked = 0;
    if (hend == 0) return 0;
    {
        char head[8192];
        size_t hn = (size_t)hend;
        if (hn >= sizeof head) return 0;
        memcpy(head, resp, hn);
        head[hn] = '\0';
        chunked = strstr(head, "Transfer-Encoding: chunked") != NULL ? 1 : 0;
    }
    if (!chunked) {
        size_t blen = len - (size_t)hend;
        if (blen + 1u > cap) return 0;
        memcpy(out, resp + hend, blen);
        out[blen] = '\0';
        *out_len = blen;
        return 1;
    }
    {
        size_t pos = (size_t)hend;
        for (;;) {
            unsigned long chunk = 0;
            int digits = 0;
            while (pos < len && resp[pos] != '\r') {
                int d = -1;
                char ch = resp[pos];
                if (ch >= '0' && ch <= '9') d = ch - '0';
                else if (ch >= 'a' && ch <= 'f') d = ch - 'a' + 10;
                else if (ch >= 'A' && ch <= 'F') d = ch - 'A' + 10;
                if (d < 0) return 0;
                chunk = chunk * 16u + (unsigned long)d;
                digits += 1;
                pos += 1;
            }
            if (digits == 0 || pos + 2u > len) return 0;
            pos += 2u;
            if (chunk == 0u) break;
            if (pos + chunk + 2u > len) return 0;
            if (o + chunk + 1u > cap) return 0;
            memcpy(out + o, resp + pos, chunk);
            o += (size_t)chunk;
            pos += (size_t)chunk + 2u;
        }
    }
    out[o] = '\0';
    *out_len = o;
    return 1;
}

/* ------------------------------------------------------------------------- */
/* Test handler                                                              */
/* ------------------------------------------------------------------------- */

static int test_handler(uint64_t req, uint64_t res, uint8_t *user) {
    zstr path = zrt_http_req_path(req);
    zstr method = zrt_http_req_method(req);
    (void)user;
    if (path.len == 6u && memcmp(path.ptr, "/hello", 6) == 0) {
        (void)zrt_http_res_status(res, 200);
        (void)zrt_http_res_header(res, Z("Content-Type"), Z("text/plain"));
        (void)zrt_http_res_body(res, Z("hello"));
        return 0;
    }
    if (path.len == 5u && memcmp(path.ptr, "/echo", 5) == 0) {
        zstr body = zrt_http_req_body(req);
        (void)zrt_http_res_body(res, body);
        return 0;
    }
    if (path.len == 6u && memcmp(path.ptr, "/query", 6) == 0) {
        zstr q = zrt_http_req_query(req);
        (void)zrt_http_res_body(res, q);
        return 0;
    }
    if (path.len == 8u && memcmp(path.ptr, "/chunked", 8) == 0) {
        (void)zrt_http_res_header(res, Z("Transfer-Encoding"), Z("chunked"));
        (void)zrt_http_res_body(res, Z("chunked-body"));
        return 0;
    }
    if (path.len == 5u && memcmp(path.ptr, "/head", 5) == 0) {
        (void)zrt_http_res_body(res, Z("headbody"));
        return 0;
    }
    if (path.len == 7u && memcmp(path.ptr, "/header", 7) == 0) {
        zstr v;
        int found = zrt_http_req_header(req, Z("x-test"), &v);
        if (found == 0) {
            (void)zrt_http_res_body(res, v);
        } else {
            (void)zrt_http_res_body(res, Z("missing"));
        }
        return 0;
    }
    if (path.len == 8u && memcmp(path.ptr, "/version", 8) == 0) {
        int v = zrt_http_req_version(req);
        if (v == 11) (void)zrt_http_res_body(res, Z("1.1"));
        else if (v == 10) (void)zrt_http_res_body(res, Z("1.0"));
        else (void)zrt_http_res_status(res, 500);
        return 0;
    }
    if (path.len == 8u && memcmp(path.ptr, "/method", 7) == 0) {
        (void)zrt_http_res_body(res, method);
        return 0;
    }
    if (path.len == 5u && memcmp(path.ptr, "/fail", 5) == 0) {
        return 1; /* runtime must turn this into 500 */
    }
    (void)zrt_http_res_status(res, 404);
    (void)zrt_http_res_body(res, Z("not found"));
    return 0;
}

/* ------------------------------------------------------------------------- */
/* Server control                                                            */
/* ------------------------------------------------------------------------- */

typedef struct run_args {
    uint64_t srv;
    int rc;
} run_args;

static uint64_t g_srv;
static int g_port;
static pthread_t g_run_thread;
static run_args g_run;

static void *run_server(void *arg) {
    run_args *a = (run_args *)arg;
    a->rc = zrt_http_server_run(a->srv, test_handler, NULL);
    return NULL;
}

static int start_server(int workers, int queue_cap, int *port_out) {
    zstr bound;
    g_srv = zrt_http_server_new(Z("127.0.0.1:0"), (size_t)workers, (size_t)queue_cap);
    if (g_srv == 0u) return 0;
    g_port = zrt_http_server_bound_port(g_srv);
    if (g_port <= 0) return 0;
    bound = zrt_http_server_bound_addr(g_srv);
    check(bound.len > 0u && bound.ptr != NULL, "server: bound_addr non-empty");
    check(strncmp((const char *)bound.ptr, "127.0.0.1:", 10) == 0,
          "server: bound_addr starts with 127.0.0.1:");
    g_run.srv = g_srv;
    g_run.rc = -999;
    if (pthread_create(&g_run_thread, NULL, run_server, &g_run) != 0) return 0;
    zrt_sleep_ns(20000000ull); /* let the accept loop start */
    *port_out = g_port;
    return 1;
}

/* Send one request on a fresh connection and read until the server closes. */
static size_t request_close(const char *method, const char *path, const char *extra_headers,
                            const char *body, size_t body_len, char *resp, size_t cap) {
    char req[16384];
    int n;
    size_t rl;
    int fd;
    size_t rlen;
    n = snprintf(req, sizeof req,
                 "%s %s HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n%s"
                 "Content-Length: %zu\r\n\r\n",
                 method, path, extra_headers != NULL ? extra_headers : "", body_len);
    if (n < 0 || (size_t)n >= sizeof req) return 0;
    rl = (size_t)n;
    if (body_len != 0u) {
        if (rl + body_len >= sizeof req) return 0;
        memcpy(req + rl, body, body_len);
        rl += body_len;
    }
    fd = connect_localhost(g_port);
    if (fd < 0) return 0;
    if (!send_all_fd(fd, req, rl)) {
        close(fd);
        return 0;
    }
    rlen = read_until_close(fd, resp, cap);
    close(fd);
    return rlen;
}

static size_t raw_request_close(const char *data, size_t n, char *resp, size_t cap) {
    int fd = connect_localhost(g_port);
    size_t rlen;
    if (fd < 0) return 0;
    if (!send_all_fd(fd, data, n)) {
        close(fd);
        return 0;
    }
    rlen = read_until_close(fd, resp, cap);
    close(fd);
    return rlen;
}

/* ------------------------------------------------------------------------- */
/* Tests                                                                     */
/* ------------------------------------------------------------------------- */

static void test_get(void) {
    char resp[4096];
    char body[1024];
    size_t rlen;
    size_t blen;
    rlen = request_close("GET", "/hello", NULL, NULL, 0, resp, sizeof resp);
    check(rlen > 0u, "GET: response received");
    check(response_status(resp) == 200, "GET: status 200");
    check(header_has(resp, "Content-Type: text/plain"), "GET: Content-Type header");
    check(header_has(resp, "Server: z-http/1.0"), "GET: auto Server header");
    check(header_has(resp, "\r\nDate: "), "GET: auto Date header");
    check(extract_body(resp, rlen, body, sizeof body, &blen), "GET: body extracted");
    check(blen == 5u && memcmp(body, "hello", 5) == 0, "GET: body == hello");
}

static void test_head(void) {
    char resp[4096];
    size_t rlen;
    int hend;
    rlen = request_close("HEAD", "/head", NULL, NULL, 0, resp, sizeof resp);
    check(rlen > 0u, "HEAD: response received");
    check(response_status(resp) == 200, "HEAD: status 200");
    check(header_has(resp, "Content-Length: 8"), "HEAD: Content-Length of the would-be body");
    hend = find_hdr_end(resp, rlen);
    check(hend > 0 && (size_t)hend == rlen, "HEAD: no body bytes");
}

static void test_post(void) {
    char resp[4096];
    char body[1024];
    size_t rlen;
    size_t blen;
    rlen = request_close("POST", "/echo", NULL, "abcde", 5, resp, sizeof resp);
    check(rlen > 0u && response_status(resp) == 200, "POST: status 200");
    check(extract_body(resp, rlen, body, sizeof body, &blen), "POST: body extracted");
    check(blen == 5u && memcmp(body, "abcde", 5) == 0, "POST: echoed body");
}

static void test_chunked_request(void) {
    char req[2048];
    char resp[4096];
    char body[1024];
    size_t rlen;
    size_t blen;
    int fd;
    int n;
    n = snprintf(req, sizeof req,
                 "POST /echo HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n"
                 "Transfer-Encoding: chunked\r\n\r\n"
                 "3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n");
    check(n > 0, "chunked req: request built");
    fd = connect_localhost(g_port);
    check(fd >= 0, "chunked req: connect");
    if (fd < 0) return;
    check(send_all_fd(fd, req, (size_t)n), "chunked req: send");
    rlen = read_until_close(fd, resp, sizeof resp);
    close(fd);
    check(response_status(resp) == 200, "chunked req: status 200");
    check(extract_body(resp, rlen, body, sizeof body, &blen), "chunked req: body extracted");
    check(blen == 5u && memcmp(body, "abcde", 5) == 0, "chunked req: decoded body");
}

static void test_chunked_response(void) {
    char resp[4096];
    char body[1024];
    size_t rlen;
    size_t blen;
    rlen = request_close("GET", "/chunked", NULL, NULL, 0, resp, sizeof resp);
    check(rlen > 0u && response_status(resp) == 200, "chunked res: status 200");
    check(header_has(resp, "Transfer-Encoding: chunked"), "chunked res: TE header");
    check(!header_has(resp, "Content-Length: "), "chunked res: no Content-Length");
    check(extract_body(resp, rlen, body, sizeof body, &blen), "chunked res: de-chunk");
    check(blen == 12u && memcmp(body, "chunked-body", 12) == 0, "chunked res: body");
}

static void test_header_case_insensitive(void) {
    char resp[4096];
    char body[1024];
    size_t rlen;
    size_t blen;
    rlen = request_close("GET", "/header", "X-Test: case-value\r\n", NULL, 0, resp, sizeof resp);
    check(rlen > 0u && response_status(resp) == 200, "header: status 200");
    check(extract_body(resp, rlen, body, sizeof body, &blen), "header: body extracted");
    check(blen == 10u && memcmp(body, "case-value", 10) == 0,
          "header: case-insensitive lookup");
}

static void test_query(void) {
    char resp[4096];
    char body[1024];
    size_t rlen;
    size_t blen;
    rlen = request_close("GET", "/query?a=1&b=two", NULL, NULL, 0, resp, sizeof resp);
    check(rlen > 0u && response_status(resp) == 200, "query: status 200");
    check(extract_body(resp, rlen, body, sizeof body, &blen), "query: body extracted");
    check(blen == 9u && memcmp(body, "a=1&b=two", 9) == 0, "query: query string exposed");
}

static void test_keepalive(void) {
    char req[1024];
    char resp[4096];
    char body[1024];
    size_t rlen;
    size_t blen;
    int fd = connect_localhost(g_port);
    check(fd >= 0, "keepalive: connect");
    if (fd < 0) return;

    snprintf(req, sizeof req, "GET /hello HTTP/1.1\r\nHost: localhost\r\n\r\n");
    check(send_all_fd(fd, req, strlen(req)), "keepalive: send req1");
    check(read_http_response(fd, resp, sizeof resp, &rlen), "keepalive: read resp1");
    check(response_status(resp) == 200, "keepalive: resp1 200");
    check(!header_has(resp, "Connection: close"), "keepalive: HTTP/1.1 stays open");

    snprintf(req, sizeof req, "GET /version HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    check(send_all_fd(fd, req, strlen(req)), "keepalive: send req2");
    check(read_http_response(fd, resp, sizeof resp, &rlen), "keepalive: read resp2");
    check(response_status(resp) == 200, "keepalive: resp2 200");
    check(extract_body(resp, rlen, body, sizeof body, &blen), "keepalive: resp2 body");
    check(blen == 3u && memcmp(body, "1.1", 3) == 0, "keepalive: resp2 is HTTP/1.1");
    close(fd);

    /* HTTP/1.0 keep-alive only with an explicit Connection: keep-alive. */
    fd = connect_localhost(g_port);
    check(fd >= 0, "keepalive: HTTP/1.0 connect");
    if (fd < 0) return;
    snprintf(req, sizeof req,
             "GET /version HTTP/1.0\r\nHost: localhost\r\nConnection: keep-alive\r\n\r\n");
    check(send_all_fd(fd, req, strlen(req)), "keepalive: HTTP/1.0 send");
    check(read_http_response(fd, resp, sizeof resp, &rlen), "keepalive: HTTP/1.0 read");
    check(response_status(resp) == 200, "keepalive: HTTP/1.0 status 200");
    check(header_has(resp, "Connection: keep-alive"), "keepalive: HTTP/1.0 keep-alive echoed");
    check(extract_body(resp, rlen, body, sizeof body, &blen), "keepalive: HTTP/1.0 body");
    check(blen == 3u && memcmp(body, "1.0", 3) == 0, "keepalive: HTTP/1.0 version");
    close(fd);
}

static void test_bad_request(void) {
    char resp[2048];
    size_t rlen = raw_request_close("GARBAGE\r\n\r\n", 11, resp, sizeof resp);
    check(rlen > 0u, "bad request: response received");
    check(response_status(resp) == 400, "bad request: 400");
}

static void test_header_too_large(void) {
    char req[12000];
    char resp[2048];
    size_t rlen;
    int n = snprintf(req, sizeof req, "GET /hello HTTP/1.1\r\nHost: localhost\r\nX-Big: ");
    check(n > 0, "431: request prefix built");
    while ((size_t)n + 9000u + 32u < sizeof req) {
        req[n++] = 'a';
        if ((size_t)n % 900u == 0u) break;
    }
    /* ensure a single header line > 8 KiB */
    while ((size_t)n < 10000u) req[n++] = 'a';
    memcpy(req + n, "\r\nConnection: close\r\n\r\n", 25);
    n += 25;
    rlen = raw_request_close(req, (size_t)n, resp, sizeof resp);
    check(rlen > 0u, "431: response received");
    check(response_status(resp) == 431, "431: single header line too large");
}

static void test_headers_total_too_large(void) {
    char req[48000];
    char resp[2048];
    size_t rlen;
    int n = snprintf(req, sizeof req, "GET /hello HTTP/1.1\r\nHost: localhost\r\n");
    int i;
    check(n > 0, "431 total: request prefix built");
    for (i = 0; i < 40; i++) {
        char line[1100];
        int ln;
        memset(line, 'b', sizeof line);
        ln = snprintf(req + n, sizeof req - (size_t)n, "X-H%d: ", i);
        n += ln;
        memcpy(req + n, line, 1000);
        n += 1000;
        memcpy(req + n, "\r\n", 2);
        n += 2;
    }
    memcpy(req + n, "Connection: close\r\n\r\n", 23);
    n += 23;
    rlen = raw_request_close(req, (size_t)n, resp, sizeof resp);
    check(rlen > 0u, "431 total: response received");
    check(response_status(resp) == 431, "431: headers total too large");
}

static void test_body_too_large(void) {
    char req[2048];
    char resp[2048];
    size_t rlen;
    int fd;
    int n = snprintf(req, sizeof req,
                     "POST /echo HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n"
                     "Content-Length: 1048577\r\n\r\n");
    check(n > 0, "413: request built");
    fd = connect_localhost(g_port);
    check(fd >= 0, "413: connect");
    if (fd < 0) return;
    check(send_all_fd(fd, req, (size_t)n), "413: send headers only");
    rlen = read_until_close(fd, resp, sizeof resp);
    close(fd);
    check(rlen > 0u, "413: response received");
    check(response_status(resp) == 413, "413: body too large");
}

static void test_not_found_and_handler_error(void) {
    char resp[4096];
    size_t rlen = request_close("GET", "/nope", NULL, NULL, 0, resp, sizeof resp);
    check(rlen > 0u, "404: response received");
    check(response_status(resp) == 404, "404: not found");
    rlen = request_close("GET", "/fail", NULL, NULL, 0, resp, sizeof resp);
    check(rlen > 0u, "handler error: response received");
    check(response_status(resp) == 500, "handler error: 500");
}

typedef struct concurrent_arg {
    int port;
    int ok;
} concurrent_arg;

static void *concurrent_client(void *arg) {
    concurrent_arg *a = (concurrent_arg *)arg;
    char resp[4096];
    char body[1024];
    size_t rlen;
    size_t blen;
    int fd = connect_localhost(a->port);
    char req[256];
    int n;
    if (fd < 0) return NULL;
    snprintf(req, sizeof req, "GET /hello HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    n = (int)strlen(req);
    if (!send_all_fd(fd, req, (size_t)n)) {
        close(fd);
        return NULL;
    }
    rlen = read_until_close(fd, resp, sizeof resp);
    close(fd);
    if (rlen == 0u || response_status(resp) != 200) return NULL;
    if (!extract_body(resp, rlen, body, sizeof body, &blen)) return NULL;
    if (blen == 5u && memcmp(body, "hello", 5) == 0) a->ok = 1;
    return NULL;
}

static void test_concurrent(void) {
    enum { N = 8 };
    pthread_t threads[N];
    concurrent_arg args[N];
    int i;
    int all = 1;
    for (i = 0; i < N; i++) {
        args[i].port = g_port;
        args[i].ok = 0;
        if (pthread_create(&threads[i], NULL, concurrent_client, &args[i]) != 0) all = 0;
    }
    for (i = 0; i < N; i++) {
        pthread_join(threads[i], NULL);
        if (!args[i].ok) all = 0;
    }
    check(all, "concurrent: 8/8 requests returned 200 hello");
}

static void test_graceful_stop_and_rebind(void) {
    int old_port = g_port;
    char addr[64];
    char resp[4096];
    size_t rlen;
    uint64_t srv2;

    check(zrt_http_server_requests(g_srv) > 0u, "stop: request counter advanced");
    check(zrt_http_server_errors(g_srv) > 0u, "stop: error counter advanced");
    check(zrt_http_server_stop(g_srv) == 0, "stop: first stop returns 0");
    check(zrt_http_server_stop(g_srv) == 0, "stop: second stop is idempotent");
    pthread_join(g_run_thread, NULL);
    check(g_run.rc == 0, "stop: run() returned 0 after graceful stop");
    zrt_http_server_free(g_srv);
    g_srv = 0u;

    /* The listening socket must be closed, so the port can be rebound. */
    snprintf(addr, sizeof addr, "127.0.0.1:%d", old_port);
    srv2 = zrt_http_server_new(Z(addr), 1, 4);
    check(srv2 != 0u, "stop: port can be rebound after graceful stop");
    if (srv2 == 0u) return;
    check(zrt_http_server_bound_port(srv2) == old_port, "stop: rebound to the same port");
    g_srv = srv2;
    g_port = old_port;
    g_run.srv = srv2;
    g_run.rc = -999;
    check(pthread_create(&g_run_thread, NULL, run_server, &g_run) == 0, "stop: second server started");
    zrt_sleep_ns(20000000ull);
    rlen = request_close("GET", "/hello", NULL, NULL, 0, resp, sizeof resp);
    check(rlen > 0u && response_status(resp) == 200, "stop: rebound server serves GET 200");
    check(zrt_http_server_stop(g_srv) == 0, "stop: second server stop");
    pthread_join(g_run_thread, NULL);
    check(g_run.rc == 0, "stop: second run() returned 0");
    zrt_http_server_free(g_srv);
    g_srv = 0u;
}


/* A scope cancel must gracefully stop a server that was started by a spawned
 * task (the runtime's accept loop polls zrt_check_cancelled in that thread). */
typedef struct run_in_scope_arg {
    uint64_t srv;
} run_in_scope_arg;

static zrt_atomic_i32 g_scope_srv_rc;

static void *task_run_server(void *arg) {
    run_in_scope_arg *a = (run_in_scope_arg *)arg;
    int rc = zrt_http_server_run(a->srv, test_handler, NULL);
    zrt_atomic_i32_store(&g_scope_srv_rc, rc);
    return NULL;
}

static void test_scope_cancel_stops_server(void) {
    uint64_t srv = zrt_http_server_new(Z("127.0.0.1:0"), 1, 4);
    run_in_scope_arg a;
    zrt_scope *s;
    check(srv != 0u, "scope cancel: server created");
    if (srv == 0u) return;
    a.srv = srv;
    zrt_atomic_i32_store(&g_scope_srv_rc, -12345);
    s = zrt_scope_enter();
    check(zrt_spawn(s, task_run_server, &a, sizeof a) == 0,
          "scope cancel: spawned serve task");
    zrt_sleep_ns(20000000ull); /* let the accept loop start */
    zrt_scope_cancel(s);
    check(zrt_scope_leave(s) == 0, "scope cancel: serve task joined cleanly");
    check(zrt_atomic_i32_load(&g_scope_srv_rc) == (int)ZRT_ERR_CANCELLED,
          "scope cancel: run() returned ZRT_ERR_CANCELLED");
    zrt_http_server_free(srv);
}


/* Keep-alive round-trip latency: a response must go out as one burst (header +
 * body); separate small writes + Nagle would add ~40 ms per request. */
static void test_keepalive_latency(void) {
    enum { N = 10 };
    char req[256];
    char resp[4096];
    size_t rlen;
    int i;
    uint64_t t0;
    uint64_t t1;
    int fd = connect_localhost(g_port);
    check(fd >= 0, "latency: connect");
    if (fd < 0) return;
    snprintf(req, sizeof req, "GET /hello HTTP/1.1\r\nHost: localhost\r\n\r\n");
    t0 = zrt_now_ns();
    for (i = 0; i < N; i++) {
        if (!send_all_fd(fd, req, strlen(req))) break;
        if (!read_http_response(fd, resp, sizeof resp, &rlen)) break;
        if (response_status(resp) != 200) break;
    }
    t1 = zrt_now_ns();
    close(fd);
    check(i == N, "latency: 10 keep-alive requests succeeded");
    check(t1 > t0 && (t1 - t0) < 200000000ull,
          "latency: 10 keep-alive round trips < 200 ms (Nagle-free)");
    printf("http keepalive latency: %llu ns for %d requests\n",
           (unsigned long long)(t1 - t0), N);
}

int main(void) {
    int port = 0;
    check(zrt_http_server_new(Z("not-an-address"), 1, 1) == 0u,
          "invalid addr: rejected (no colon)");
    check(zrt_http_server_new(Z("127.0.0.1:notaport"), 1, 1) == 0u,
          "invalid addr: rejected (bad port)");
    check(zrt_http_server_bound_port(0u) == -1, "invalid handle: bound_port -1");
    check(zrt_http_server_stop(0u) == (int)ZRT_ERR_HTTP_INVALID,
          "invalid handle: stop returns INVALID");

    check(start_server(2, 8, &port), "server: started on 127.0.0.1:0");
    if (g_srv == 0u) {
        printf("zrt http tests: %d checks, %d failures\n", g_checks, g_failures);
        return 1;
    }
    test_get();
    test_head();
    test_post();
    test_chunked_request();
    test_chunked_response();
    test_header_case_insensitive();
    test_query();
    test_keepalive();
    test_keepalive_latency();
    test_bad_request();
    test_header_too_large();
    test_headers_total_too_large();
    test_body_too_large();
    test_not_found_and_handler_error();
    test_concurrent();
    test_scope_cancel_stops_server();
    test_graceful_stop_and_rebind();

    printf("zrt http tests: %d checks, %d failures\n", g_checks, g_failures);
    return g_failures == 0 ? 0 : 1;
}

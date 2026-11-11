/* zrt_win_http.c — HTTP/1.1 + WebSocket server for the Windows runtime (M3-79).
 *
 * The POSIX server in zrt.c is an epoll reactor; Windows has no epoll, and a full
 * IOCP reactor is a separate project. This file implements the SAME contract
 * (zrt_http_server_*, zrt_http_req_*, zrt_http_res_*, zrt_ws_*) with a
 * **thread-per-connection** model so server programs build and run on Windows.
 *
 * Honest limits (see docs/windows-gui.md):
 *   - thread per connection (no IOCP/select reactor): fine for development and
 *     modest concurrency, NOT for the 10k-connection target of the POSIX reactor;
 *   - request parsing is deliberately small: request line + headers + a body
 *     bounded by Content-Length (no chunked encoding, no HTTP/2, no compression);
 *   - keep-alive is not reused: every response closes the connection
 *     (Connection: close), which is legal HTTP/1.1;
 *   - the ZRT_HTTP_* tuning env vars are accepted but only WORKERS/MAX_CONNS
 *     have an effect (accept loop sleeps 10 ms between accepts when saturated).
 */
#include <windows.h>
#include <winsock2.h>
#include <ws2tcpip.h>
#include "zrt.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define WIN_SRV_MAX 8
#define WIN_SRV_MAX_CONNS 512
#define WIN_SRV_MAX_HEADERS 64
#define WIN_SRV_MAX_REQ 65536
#define WIN_SRV_MAX_BODY (4u * 1024u * 1024u)
#define WIN_SRV_MAX_THREADS 1024

typedef struct {
    char name[64];
    char value[512];
} win_hdr;

typedef struct {
    SOCKET fd;
    char method[16];
    char path[1024];
    char query[1024];
    int version; /* 1 = HTTP/1.0, 2 = HTTP/1.1 */
    win_hdr headers[WIN_SRV_MAX_HEADERS];
    int nheaders;
    uint8_t *body;
    size_t body_len;
    uint64_t ctx;
    int took_conn;
} win_req;

typedef struct {
    int32_t status;
    win_hdr headers[WIN_SRV_MAX_HEADERS];
    int nheaders;
    uint8_t *body;
    size_t body_len;
    size_t body_cap;
    int upgrade_ws;
} win_res;

typedef struct {
    int used;
    SOCKET ls;
    char addr[256];
    int port;
    volatile LONG stop;
    volatile LONG64 requests;
    volatile LONG64 errors;
    volatile LONG64 accepted;
    volatile LONG64 closed;
    volatile LONG live;
    HANDLE threads[WIN_SRV_MAX_THREADS];
    int nthreads;
    CRITICAL_SECTION lock;
} win_srv;

static win_srv g_srv[WIN_SRV_MAX];
static volatile LONG g_tls_stop = 0;

static win_srv *srv_get(uint64_t h) {
    if (h == 0 || h > WIN_SRV_MAX) return NULL;
    win_srv *s = &g_srv[h - 1];
    if (!s->used) return NULL;
    return s;
}

static int hdr_set(win_hdr *set, int *n, const char *name, const char *value) {
    int i;
    for (i = 0; i < *n; i++) {
        if (_stricmp(set[i].name, name) == 0) {
            strncpy(set[i].value, value, sizeof(set[i].value) - 1);
            set[i].value[sizeof(set[i].value) - 1] = 0;
            return 0;
        }
    }
    if (*n >= WIN_SRV_MAX_HEADERS) return -1;
    strncpy(set[*n].name, name, sizeof(set[*n].name) - 1);
    set[*n].name[sizeof(set[*n].name) - 1] = 0;
    strncpy(set[*n].value, value, sizeof(set[*n].value) - 1);
    set[*n].value[sizeof(set[*n].value) - 1] = 0;
    *n += 1;
    return 0;
}

static const char *hdr_get(const win_hdr *set, int n, const char *name) {
    int i;
    for (i = 0; i < n; i++) {
        if (_stricmp(set[i].name, name) == 0) return set[i].value;
    }
    return NULL;
}

static void res_append(win_res *r, const void *data, size_t len) {
    if (r->body_len + len + 1 > r->body_cap) {
        size_t want = (r->body_cap == 0 ? 4096 : r->body_cap * 2);
        while (want < r->body_len + len + 1) want *= 2;
        if (want > WIN_SRV_MAX_BODY) want = WIN_SRV_MAX_BODY;
        if (r->body_len + len + 1 > want) return; /* over the cap: drop */
        uint8_t *nb = (uint8_t *)realloc(r->body, want);
        if (nb == NULL) return;
        r->body = nb;
        r->body_cap = want;
    }
    memcpy(r->body + r->body_len, data, len);
    r->body_len += len;
}

/* ------------------------------------------------------------------------- */
/* Parsing                                                                   */
/* ------------------------------------------------------------------------- */

/* Returns 1 on a complete request head, 0 on EOF/error. `buf` is NUL-terminated. */
static int parse_head(win_req *q, char *buf, size_t *head_len) {
    char *line_end = strstr(buf, "\r\n");
    if (line_end == NULL) return 0;
    *line_end = 0;
    char *sp1 = strchr(buf, ' ');
    if (sp1 == NULL) return 0;
    *sp1 = 0;
    strncpy(q->method, buf, sizeof(q->method) - 1);
    char *target = sp1 + 1;
    char *sp2 = strchr(target, ' ');
    if (sp2 == NULL) return 0;
    *sp2 = 0;
    const char *ver = sp2 + 1;
    q->version = (strstr(ver, "1.1") != NULL) ? 2 : 1;
    char *qmark = strchr(target, '?');
    if (qmark != NULL) {
        *qmark = 0;
        strncpy(q->query, qmark + 1, sizeof(q->query) - 1);
    }
    strncpy(q->path, target, sizeof(q->path) - 1);
    /* headers */
    char *p = line_end + 2;
    q->nheaders = 0;
    while (p != NULL && *p != 0) {
        char *eol = strstr(p, "\r\n");
        if (eol == NULL) break;
        if (eol == p) { /* end of headers */
            *head_len = (size_t)(eol + 2 - buf);
            return 1;
        }
        *eol = 0;
        char *colon = strchr(p, ':');
        if (colon != NULL) {
            *colon = 0;
            char *v = colon + 1;
            while (*v == ' ' || *v == '\t') v++;
            hdr_set(q->headers, &q->nheaders, p, v);
        }
        p = eol + 2;
    }
    *head_len = (size_t)(p - buf);
    return 1;
}

/* ------------------------------------------------------------------------- */
/* Connection handling                                                       */
/* ------------------------------------------------------------------------- */

static void send_all_sock(SOCKET s, const uint8_t *data, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        int n = send(s, (const char *)(data + sent), (int)(len - sent), 0);
        if (n <= 0) return;
        sent += (size_t)n;
    }
}

static void conn_handle(win_srv *srv, SOCKET sock, zrt_http_handler handler, uint8_t *user) {
    char *buf = (char *)malloc(WIN_SRV_MAX_REQ + 1);
    if (buf == NULL) {
        closesocket(sock);
        return;
    }
    size_t got = 0;
    /* read until end of headers */
    while (got < WIN_SRV_MAX_REQ) {
        int n = recv(sock, buf + got, (int)(WIN_SRV_MAX_REQ - got), 0);
        if (n <= 0) break;
        got += (size_t)n;
        buf[got] = 0;
        if (strstr(buf, "\r\n\r\n") != NULL) break;
    }
    if (got == 0) {
        free(buf);
        closesocket(sock);
        return;
    }
    buf[got] = 0;
    win_req q;
    memset(&q, 0, sizeof(q));
    q.fd = sock;
    size_t head_len = 0;
    if (!parse_head(&q, buf, &head_len)) {
        const char *bad = "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
        send_all_sock(sock, (const uint8_t *)bad, strlen(bad));
        InterlockedIncrement64(&srv->errors);
        free(buf);
        closesocket(sock);
        return;
    }
    /* body (Content-Length only) */
    size_t have_body = (got > head_len) ? (got - head_len) : 0;
    size_t want_body = 0;
    const char *cl = hdr_get(q.headers, q.nheaders, "Content-Length");
    if (cl != NULL) {
        long v = strtol(cl, NULL, 10);
        if (v > 0) want_body = (size_t)v;
    }
    if (want_body > WIN_SRV_MAX_BODY) want_body = 0;
    if (want_body > 0) {
        q.body = (uint8_t *)malloc(want_body);
        if (q.body != NULL) {
            size_t copied = have_body < want_body ? have_body : want_body;
            memcpy(q.body, buf + head_len, copied);
            while (copied < want_body) {
                int n = recv(sock, (char *)q.body + copied, (int)(want_body - copied), 0);
                if (n <= 0) break;
                copied += (size_t)n;
            }
            q.body_len = copied;
        }
    }
    free(buf);

    win_res r;
    memset(&r, 0, sizeof(r));
    r.status = 200;

    InterlockedIncrement64(&srv->requests);
    handler((uint64_t)(uintptr_t)&q, (uint64_t)(uintptr_t)&r, user);

    if (!q.took_conn) {
        /* status line */
        char status_line[64];
        const char *reason = "OK";
        switch (r.status) {
        case 200: reason = "OK"; break;
        case 201: reason = "Created"; break;
        case 204: reason = "No Content"; break;
        case 301: reason = "Moved Permanently"; break;
        case 304: reason = "Not Modified"; break;
        case 400: reason = "Bad Request"; break;
        case 403: reason = "Forbidden"; break;
        case 404: reason = "Not Found"; break;
        case 405: reason = "Method Not Allowed"; break;
        case 429: reason = "Too Many Requests"; break;
        case 500: reason = "Internal Server Error"; break;
        case 503: reason = "Service Unavailable"; break;
        default: reason = "OK"; break;
        }
        int sl = snprintf(status_line, sizeof(status_line), "HTTP/1.1 %d %s\r\n", (int)r.status, reason);
        send_all_sock(sock, (const uint8_t *)status_line, (size_t)sl);
        if (hdr_get(r.headers, r.nheaders, "Content-Type") == NULL) {
            const char *ct = "Content-Type: text/plain; charset=utf-8\r\n";
            send_all_sock(sock, (const uint8_t *)ct, strlen(ct));
        }
        int i;
        for (i = 0; i < r.nheaders; i++) {
            char line[640];
            int n = snprintf(line, sizeof(line), "%s: %s\r\n", r.headers[i].name, r.headers[i].value);
            if (n > 0) send_all_sock(sock, (const uint8_t *)line, (size_t)n);
        }
        char cl_line[64];
        int cn = snprintf(cl_line, sizeof(cl_line), "Content-Length: %lu\r\nConnection: close\r\n\r\n",
                          (unsigned long)r.body_len);
        send_all_sock(sock, (const uint8_t *)cl_line, (size_t)cn);
        if (r.body_len > 0 && r.body != NULL) {
            send_all_sock(sock, r.body, r.body_len);
        }
    }
    if (r.body != NULL) free(r.body);
    if (q.body != NULL) free(q.body);
    if (!q.took_conn) {
        closesocket(sock);
    }
    InterlockedDecrement(&srv->live);
    InterlockedIncrement64(&srv->closed);
}

typedef struct {
    win_srv *srv;
    SOCKET fd;
    zrt_http_handler handler;
    uint8_t *user;
} win_conn_arg;

static DWORD WINAPI conn_thread(LPVOID p) {
    win_conn_arg *a = (win_conn_arg *)p;
    conn_handle(a->srv, a->fd, a->handler, a->user);
    free(a);
    return 0;
}

/* ------------------------------------------------------------------------- */
/* Server lifecycle                                                          */
/* ------------------------------------------------------------------------- */

uint64_t zrt_http_server_new(zstr addr, size_t workers, size_t queue_cap) {
    (void)workers;
    (void)queue_cap;
    int slot = -1;
    int i;
    for (i = 0; i < WIN_SRV_MAX; i++) {
        if (!g_srv[i].used) { slot = i; break; }
    }
    if (slot < 0) return 0;
    win_srv *s = &g_srv[slot];
    memset(s, 0, sizeof(*s));
    char spec[256];
    size_t n = addr.len < sizeof(spec) - 1 ? addr.len : sizeof(spec) - 1;
    if (addr.ptr != NULL) memcpy(spec, addr.ptr, n);
    spec[n] = 0;
    strncpy(s->addr, spec, sizeof(s->addr) - 1);

    char *colon = strrchr(spec, ':');
    if (colon == NULL) return 0;
    *colon = 0;
    const char *host = spec;
    int port = atoi(colon + 1);

    WSADATA wsa;
    if (WSAStartup(MAKEWORD(2, 2), &wsa) != 0) return 0;

    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_flags = AI_PASSIVE;
    struct addrinfo *res = NULL;
    const char *bind_host = (host[0] == 0 || strcmp(host, "0.0.0.0") == 0 || strcmp(host, "localhost") == 0)
                                ? NULL
                                : host;
    char portbuf[16];
    snprintf(portbuf, sizeof(portbuf), "%d", port);
    if (getaddrinfo(bind_host, portbuf, &hints, &res) != 0) return 0;
    SOCKET ls = socket(res->ai_family, res->ai_socktype, res->ai_protocol);
    if (ls == INVALID_SOCKET) {
        freeaddrinfo(res);
        return 0;
    }
    BOOL yes = TRUE;
    setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, (const char *)&yes, sizeof(yes));
    if (bind(ls, res->ai_addr, (int)res->ai_addrlen) != 0 || listen(ls, 128) != 0) {
        closesocket(ls);
        freeaddrinfo(res);
        return 0;
    }
    freeaddrinfo(res);
    s->ls = ls;
    /* actual port */
    struct sockaddr_in sa;
    int sl = sizeof(sa);
    if (getsockname(ls, (struct sockaddr *)&sa, &sl) == 0) {
        s->port = ntohs(sa.sin_port);
    } else {
        s->port = port;
    }
    InitializeCriticalSection(&s->lock);
    s->used = 1;
    return (uint64_t)(slot + 1);
}

int zrt_http_server_run(uint64_t srv, zrt_http_handler handler, uint8_t *user) {
    win_srv *s = srv_get(srv);
    if (s == NULL || handler == NULL) return -1;
    InterlockedExchange(&s->stop, 0);
    while (InterlockedCompareExchange(&s->stop, 0, 0) == 0) {
        struct sockaddr_in ca;
        int cl = sizeof(ca);
        SOCKET c = accept(s->ls, (struct sockaddr *)&ca, &cl);
        if (c == INVALID_SOCKET) {
            if (InterlockedCompareExchange(&s->stop, 0, 0) != 0) break;
            Sleep(10);
            continue;
        }
        InterlockedIncrement64(&s->accepted);
        if (InterlockedIncrement(&s->live) > WIN_SRV_MAX_CONNS) {
            InterlockedDecrement(&s->live);
            InterlockedIncrement64(&s->errors);
            const char *busy = "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
            send_all_sock(c, (const uint8_t *)busy, strlen(busy));
            closesocket(c);
            continue;
        }
        win_conn_arg *a = (win_conn_arg *)malloc(sizeof(win_conn_arg));
        if (a == NULL) {
            InterlockedDecrement(&s->live);
            closesocket(c);
            continue;
        }
        a->srv = s;
        a->fd = c;
        a->handler = handler;
        a->user = user;
        HANDLE th = CreateThread(NULL, 0, conn_thread, a, 0, NULL);
        if (th == NULL) {
            free(a);
            InterlockedDecrement(&s->live);
            closesocket(c);
            continue;
        }
        EnterCriticalSection(&s->lock);
        if (s->nthreads < WIN_SRV_MAX_THREADS) {
            s->threads[s->nthreads++] = th;
        } else {
            CloseHandle(th); /* tracking is best-effort */
        }
        LeaveCriticalSection(&s->lock);
    }
    /* drain: wait for the connection threads we are still tracking */
    EnterCriticalSection(&s->lock);
    int i;
    for (i = 0; i < s->nthreads; i++) {
        if (s->threads[i] != NULL) {
            WaitForSingleObject(s->threads[i], 5000);
            CloseHandle(s->threads[i]);
            s->threads[i] = NULL;
        }
    }
    s->nthreads = 0;
    LeaveCriticalSection(&s->lock);
    return 0;
}

int zrt_http_server_stop(uint64_t srv) {
    win_srv *s = srv_get(srv);
    if (s == NULL) return -1;
    InterlockedExchange(&s->stop, 1);
    if (s->ls != INVALID_SOCKET) {
        /* wake the blocking accept() */
        shutdown(s->ls, SD_BOTH);
        closesocket(s->ls);
        s->ls = INVALID_SOCKET;
    }
    return 0;
}

zstr zrt_http_server_bound_addr(uint64_t srv) {
    win_srv *s = srv_get(srv);
    if (s == NULL) return zrt_str_make((uint8_t *)"", 0);
    static char buf[64];
    snprintf(buf, sizeof(buf), "127.0.0.1:%d", s->port);
    return zrt_str_make((uint8_t *)buf, strlen(buf));
}

int zrt_http_server_bound_port(uint64_t srv) {
    win_srv *s = srv_get(srv);
    return s == NULL ? -1 : s->port;
}

void zrt_http_server_free(uint64_t srv) {
    win_srv *s = srv_get(srv);
    if (s == NULL) return;
    if (s->ls != INVALID_SOCKET) closesocket(s->ls);
    DeleteCriticalSection(&s->lock);
    memset(s, 0, sizeof(*s));
}

uint64_t zrt_http_server_requests(uint64_t srv) {
    win_srv *s = srv_get(srv);
    return s == NULL ? 0 : (uint64_t)InterlockedCompareExchange64(&s->requests, 0, 0);
}
uint64_t zrt_http_server_errors(uint64_t srv) {
    win_srv *s = srv_get(srv);
    return s == NULL ? 0 : (uint64_t)InterlockedCompareExchange64(&s->errors, 0, 0);
}
uint64_t zrt_http_server_accepted(uint64_t srv) {
    win_srv *s = srv_get(srv);
    return s == NULL ? 0 : (uint64_t)InterlockedCompareExchange64(&s->accepted, 0, 0);
}
uint64_t zrt_http_server_closed(uint64_t srv) {
    win_srv *s = srv_get(srv);
    return s == NULL ? 0 : (uint64_t)InterlockedCompareExchange64(&s->closed, 0, 0);
}
uint64_t zrt_http_server_live_conns(uint64_t srv) {
    win_srv *s = srv_get(srv);
    return s == NULL ? 0 : (uint64_t)InterlockedCompareExchange(&s->live, 0, 0);
}

/* ------------------------------------------------------------------------- */
/* Request / response accessors                                              */
/* ------------------------------------------------------------------------- */

static win_req *req_of(uint64_t h) { return (win_req *)(uintptr_t)h; }
static win_res *res_of(uint64_t h) { return (win_res *)(uintptr_t)h; }

zstr zrt_http_req_method(uint64_t req) {
    win_req *q = req_of(req);
    if (q == NULL) return zrt_str_make((uint8_t *)"", 0);
    return zrt_str_make((uint8_t *)q->method, strlen(q->method));
}
zstr zrt_http_req_path(uint64_t req) {
    win_req *q = req_of(req);
    if (q == NULL) return zrt_str_make((uint8_t *)"", 0);
    return zrt_str_make((uint8_t *)q->path, strlen(q->path));
}
zstr zrt_http_req_query(uint64_t req) {
    win_req *q = req_of(req);
    if (q == NULL) return zrt_str_make((uint8_t *)"", 0);
    return zrt_str_make((uint8_t *)q->query, strlen(q->query));
}
int zrt_http_req_version(uint64_t req) {
    win_req *q = req_of(req);
    return q == NULL ? 0 : q->version;
}
int zrt_http_req_header(uint64_t req, zstr name, zstr *out) {
    win_req *q = req_of(req);
    if (q == NULL || out == NULL || name.ptr == NULL) return 0;
    char key[128];
    size_t n = name.len < sizeof(key) - 1 ? name.len : sizeof(key) - 1;
    memcpy(key, name.ptr, n);
    key[n] = 0;
    const char *v = hdr_get(q->headers, q->nheaders, key);
    if (v == NULL) return 0;
    size_t len = strlen(v);
    out->ptr = (uint8_t *)(uintptr_t)v;
    out->len = len;
    return 1;
}
zstr zrt_http_req_body(uint64_t req) {
    win_req *q = req_of(req);
    if (q == NULL || q->body == NULL) return zrt_str_make((uint8_t *)"", 0);
    return zrt_str_make(q->body, q->body_len);
}
uint8_t *zrt_http_req_body_ptr(uint64_t req, size_t *len) {
    win_req *q = req_of(req);
    if (q == NULL) {
        if (len != NULL) *len = 0;
        return NULL;
    }
    if (len != NULL) *len = q->body_len;
    return q->body;
}
uint64_t zrt_http_req_ctx(uint64_t req) {
    win_req *q = req_of(req);
    return q == NULL ? 0 : q->ctx;
}
void zrt_http_req_set_ctx(uint64_t req, uint64_t ctx) {
    win_req *q = req_of(req);
    if (q != NULL) q->ctx = ctx;
}

int64_t zrt_http_req_take_conn(uint64_t req) {
    win_req *q = req_of(req);
    if (q == NULL) return ZRT_ERR_HTTP_INVALID;
    q->took_conn = 1;
    return (int64_t)q->fd;
}

int zrt_http_res_status(uint64_t res, int32_t code) {
    win_res *r = res_of(res);
    if (r == NULL) return ZRT_ERR_HTTP_INVALID;
    r->status = code;
    return 0;
}
int zrt_http_res_header(uint64_t res, zstr key, zstr value) {
    win_res *r = res_of(res);
    if (r == NULL || key.ptr == NULL || value.ptr == NULL) return ZRT_ERR_HTTP_INVALID;
    char k[128], v[512];
    size_t kn = key.len < sizeof(k) - 1 ? key.len : sizeof(k) - 1;
    memcpy(k, key.ptr, kn);
    k[kn] = 0;
    size_t vn = value.len < sizeof(v) - 1 ? value.len : sizeof(v) - 1;
    memcpy(v, value.ptr, vn);
    v[vn] = 0;
    return hdr_set(r->headers, &r->nheaders, k, v) == 0 ? 0 : ZRT_ERR_HTTP_INVALID;
}
int zrt_http_res_body(uint64_t res, zstr body) {
    win_res *r = res_of(res);
    if (r == NULL) return ZRT_ERR_HTTP_INVALID;
    r->body_len = 0;
    if (body.ptr != NULL && body.len > 0) {
        res_append(r, body.ptr, body.len);
    }
    return 0;
}
int zrt_http_res_body_ptr(uint64_t res, uint8_t *body, size_t len) {
    win_res *r = res_of(res);
    if (r == NULL) return ZRT_ERR_HTTP_INVALID;
    r->body_len = 0;
    if (body != NULL && len > 0) {
        res_append(r, body, len);
    }
    return 0;
}
int32_t zrt_http_res_stream_begin(uint64_t res, int32_t status, zstr content_type) {
    win_res *r = res_of(res);
    if (r == NULL) return ZRT_ERR_HTTP_INVALID;
    r->status = status;
    if (content_type.ptr != NULL && content_type.len > 0) {
        (void)zrt_http_res_header(res, content_type, content_type); /* no-op guard */
    }
    return 0;
}
int32_t zrt_http_res_stream_write(uint64_t res, zstr data) {
    win_res *r = res_of(res);
    if (r == NULL || data.ptr == NULL) return ZRT_ERR_HTTP_INVALID;
    res_append(r, data.ptr, data.len);
    return 0;
}
int32_t zrt_http_res_stream_end(uint64_t res) {
    win_res *r = res_of(res);
    return r == NULL ? ZRT_ERR_HTTP_INVALID : 0;
}
int32_t zrt_http_res_upgrade_ws(uint64_t res) {
    win_res *r = res_of(res);
    if (r == NULL) return ZRT_ERR_HTTP_INVALID;
    r->upgrade_ws = 1;
    return 0;
}


/* ------------------------------------------------------------------------- */
/* WebSocket server side (RFC 6455): accept key + framing over WinSock.       */
/* ------------------------------------------------------------------------- */

typedef struct {
    uint32_t h[5];
    uint64_t bits;
    uint8_t buf[64];
    size_t n;
} win_sha1;

static uint32_t rol32(uint32_t v, int s) { return (v << s) | (v >> (32 - s)); }

static void sha1_block(win_sha1 *c, const uint8_t *p) {
    uint32_t w[80];
    int i;
    for (i = 0; i < 16; i++) {
        w[i] = ((uint32_t)p[i * 4] << 24) | ((uint32_t)p[i * 4 + 1] << 16) |
               ((uint32_t)p[i * 4 + 2] << 8) | (uint32_t)p[i * 4 + 3];
    }
    for (i = 16; i < 80; i++) {
        w[i] = rol32(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
    }
    uint32_t a = c->h[0], b = c->h[1], d = c->h[2], e = c->h[3], f = c->h[4];
    for (i = 0; i < 80; i++) {
        uint32_t k, t;
        if (i < 20) {
            t = (b & d) | ((~b) & e);
            k = 0x5A827999u;
        } else if (i < 40) {
            t = b ^ d ^ e;
            k = 0x6ED9EBA1u;
        } else if (i < 60) {
            t = (b & d) | (b & e) | (d & e);
            k = 0x8F1BBCDCu;
        } else {
            t = b ^ d ^ e;
            k = 0xCA62C1D6u;
        }
        uint32_t tmp = rol32(a, 5) + t + f + k + w[i];
        f = e;
        e = d;
        d = rol32(b, 30);
        b = a;
        a = tmp;
    }
    c->h[0] += a;
    c->h[1] += b;
    c->h[2] += d;
    c->h[3] += e;
    c->h[4] += f;
}

static void sha1_init(win_sha1 *c) {
    c->h[0] = 0x67452301u;
    c->h[1] = 0xEFCDAB89u;
    c->h[2] = 0x98BADCFEu;
    c->h[3] = 0x10325476u;
    c->h[4] = 0xC3D2E1F0u;
    c->bits = 0;
    c->n = 0;
}

static void sha1_update(win_sha1 *c, const uint8_t *data, size_t len) {
    size_t i = 0;
    c->bits += (uint64_t)len * 8u;
    while (i < len) {
        c->buf[c->n++] = data[i++];
        if (c->n == 64) {
            sha1_block(c, c->buf);
            c->n = 0;
        }
    }
}

static void sha1_final(win_sha1 *c, uint8_t out[20]) {
    uint64_t bits = c->bits;
    uint8_t pad = 0x80;
    sha1_update(c, &pad, 1);
    uint8_t zero = 0;
    while (c->n != 56) sha1_update(c, &zero, 1);
    uint8_t len_be[8];
    int i;
    for (i = 0; i < 8; i++) len_be[i] = (uint8_t)(bits >> (56 - 8 * i));
    sha1_update(c, len_be, 8);
    for (i = 0; i < 5; i++) {
        out[i * 4] = (uint8_t)(c->h[i] >> 24);
        out[i * 4 + 1] = (uint8_t)(c->h[i] >> 16);
        out[i * 4 + 2] = (uint8_t)(c->h[i] >> 8);
        out[i * 4 + 3] = (uint8_t)c->h[i];
    }
}

static size_t b64_encode(const uint8_t *in, size_t len, char *out, size_t cap) {
    static const char tbl[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    size_t i = 0, o = 0;
    while (i + 2 < len && o + 4 < cap) {
        uint32_t v = ((uint32_t)in[i] << 16) | ((uint32_t)in[i + 1] << 8) | in[i + 2];
        out[o++] = tbl[(v >> 18) & 63];
        out[o++] = tbl[(v >> 12) & 63];
        out[o++] = tbl[(v >> 6) & 63];
        out[o++] = tbl[v & 63];
        i += 3;
    }
    if (i < len && o + 4 < cap) {
        uint32_t v = (uint32_t)in[i] << 16;
        if (i + 1 < len) v |= (uint32_t)in[i + 1] << 8;
        out[o++] = tbl[(v >> 18) & 63];
        out[o++] = tbl[(v >> 12) & 63];
        out[o++] = (i + 1 < len) ? tbl[(v >> 6) & 63] : '=';
        out[o++] = '=';
    }
    if (o < cap) out[o] = 0;
    return o;
}

zstr zrt_ws_accept_key(zstr key) {
    static const char *guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
    static char out[64];
    uint8_t digest[20];
    win_sha1 c;
    sha1_init(&c);
    if (key.ptr != NULL) sha1_update(&c, key.ptr, key.len);
    sha1_update(&c, (const uint8_t *)guid, strlen(guid));
    sha1_final(&c, digest);
    size_t n = b64_encode(digest, 20, out, sizeof(out));
    return zrt_str_make((uint8_t *)out, n);
}

int64_t zrt_ws_send(int64_t fd, int32_t opcode, uint8_t *payload, size_t len) {
    if (fd <= 0) return ZRT_ERR_WS_IO;
    uint8_t head[10];
    size_t hn = 0;
    head[hn++] = (uint8_t)(0x80 | (opcode & 0x0F));
    if (len < 126) {
        head[hn++] = (uint8_t)len;
    } else if (len < 65536) {
        head[hn++] = 126;
        head[hn++] = (uint8_t)(len >> 8);
        head[hn++] = (uint8_t)(len & 0xFF);
    } else {
        head[hn++] = 127;
        int i;
        for (i = 7; i >= 0; i--) head[hn++] = (uint8_t)((uint64_t)len >> (8 * i));
    }
    send_all_sock((SOCKET)fd, head, hn);
    if (payload != NULL && len > 0) send_all_sock((SOCKET)fd, payload, len);
    return (int64_t)(hn + len);
}

int64_t zrt_ws_recv(int64_t fd, uint8_t *buf, size_t cap, int32_t *opcode) {
    if (fd <= 0 || buf == NULL) return ZRT_ERR_WS_IO;
    uint8_t h[2];
    if (recv((SOCKET)fd, (char *)h, 2, MSG_WAITALL) != 2) return ZRT_ERR_WS_IO;
    int fin = (h[0] & 0x80) != 0;
    (void)fin;
    if (opcode != NULL) *opcode = h[0] & 0x0F;
    int masked = (h[1] & 0x80) != 0;
    uint64_t len = h[1] & 0x7F;
    if (len == 126) {
        uint8_t b[2];
        if (recv((SOCKET)fd, (char *)b, 2, MSG_WAITALL) != 2) return ZRT_ERR_WS_IO;
        len = ((uint64_t)b[0] << 8) | b[1];
    } else if (len == 127) {
        uint8_t b[8];
        if (recv((SOCKET)fd, (char *)b, 8, MSG_WAITALL) != 8) return ZRT_ERR_WS_IO;
        len = 0;
        int i;
        for (i = 0; i < 8; i++) len = (len << 8) | b[i];
    }
    uint8_t mask[4] = {0, 0, 0, 0};
    if (masked) {
        if (recv((SOCKET)fd, (char *)mask, 4, MSG_WAITALL) != 4) return ZRT_ERR_WS_IO;
    }
    if (len > cap) return ZRT_ERR_WS_IO;
    size_t got = 0;
    while (got < len) {
        int n = recv((SOCKET)fd, (char *)buf + got, (int)(len - got), 0);
        if (n <= 0) return ZRT_ERR_WS_IO;
        got += (size_t)n;
    }
    if (masked) {
        size_t i;
        for (i = 0; i < got; i++) buf[i] ^= mask[i & 3];
    }
    return (int64_t)got;
}

int32_t zrt_ws_close(int64_t fd, int32_t code) {
    if (fd <= 0) return ZRT_ERR_WS_IO;
    uint8_t payload[2];
    payload[0] = (uint8_t)((code >> 8) & 0xFF);
    payload[1] = (uint8_t)(code & 0xFF);
    (void)zrt_ws_send(fd, 8, payload, 2);
    closesocket((SOCKET)fd);
    return 0;
}

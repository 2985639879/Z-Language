/* test_zrt_ws.c — M2-24 WebSocket server runtime test (RFC 6455).
 *
 * Loopback-only: starts the runtime HTTP server with a WebSocket handler and
 * drives it with a raw TCP client built on zrt_net_*: SHA-1/base64 accept-key
 * vectors, 101 handshake, text/binary echo, ping->pong, mask validation,
 * overlong frame (TOOBIG), close handshake and error paths.
 *
 * Build & run:
 *   zig cc -std=c11 -O2 -Wall -Wextra -Werror -pthread runtime/zrt.c \
 *       runtime/test_zrt_ws.c -I runtime -o /tmp/zrt_ws_test && /tmp/zrt_ws_test
 */
#define _POSIX_C_SOURCE 200809L

#include "zrt.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <pthread.h>
#include <time.h>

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

static int zstr_eq(zstr a, const char *b) {
    size_t n = strlen(b);
    return a.len == n && a.ptr != NULL && memcmp(a.ptr, b, n) == 0;
}

/* ------------------------------------------------------------------------- */
/* Server side: HTTP handler that upgrades /ws and runs the WS echo loop    */
/* ------------------------------------------------------------------------- */

#define WS_TEST_BUF 4096u

static void ws_serve_loop(int64_t fd) {
    uint8_t *buf = (uint8_t *)malloc(WS_TEST_BUF);
    if (buf == NULL) {
        (void)zrt_ws_close(fd, 1011);
        return;
    }
    for (;;) {
        int32_t opcode = 0;
        int64_t n = zrt_ws_recv(fd, buf, WS_TEST_BUF, &opcode);
        if (n == (int64_t)ZRT_ERR_WS_CLOSED) {
            (void)zrt_ws_close(fd, 1000); /* completes the close handshake */
            break;
        }
        if (n < 0) {
            int code = (n == (int64_t)ZRT_ERR_WS_TOOBIG) ? 1009 : 1002;
            (void)zrt_ws_close(fd, code);
            break;
        }
        if (opcode == 9) { /* ping -> pong */
            if (zrt_ws_send(fd, 10, buf, (size_t)n) < 0) break;
            continue;
        }
        if (zrt_ws_send(fd, opcode, buf, (size_t)n) < 0) break; /* echo */
    }
    free(buf);
}

static int ws_handler(uint64_t req, uint64_t res, uint8_t *user) {
    zstr path = zrt_http_req_path(req);
    (void)user;
    if (zstr_eq(path, "/ws")) {
        int64_t fd;
        if (zrt_http_res_upgrade_ws(res) != 0) return 1;
        fd = zrt_http_req_take_conn(req);
        if (fd < 0) return 1;
        ws_serve_loop(fd);
        return 0;
    }
    if (zstr_eq(path, "/wsheaders")) {
        /* Regression: handler sets the three upgrade headers itself; the 101
         * response must carry them (runtime previously dropped them). */
        zstr key;
        zstr accept;
        if (zrt_http_req_header(req, zs("sec-websocket-key"), &key) != 0) return 1;
        accept = zrt_ws_accept_key(key);
        (void)zrt_http_res_header(res, zs("Upgrade"), zs("websocket"));
        (void)zrt_http_res_header(res, zs("Connection"), zs("Upgrade"));
        (void)zrt_http_res_header(res, zs("Sec-WebSocket-Accept"), accept);
        if (zrt_http_res_upgrade_ws(res) != 0) return 1;
        {
            int64_t fd = zrt_http_req_take_conn(req);
            if (fd < 0) return 1;
            ws_serve_loop(fd);
        }
        return 0;
    }
    if (zstr_eq(path, "/wsbad")) {
        /* take_conn is only valid after upgrade_ws: must return an error and
         * the handler can still send a normal HTTP response. */
        int64_t fd = zrt_http_req_take_conn(req);
        if (fd < 0) {
            (void)zrt_http_res_status(res, 400);
            (void)zrt_http_res_body(res, zs("bad upgrade"));
            return 0;
        }
        (void)zrt_ws_close(fd, 1000);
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
    s->rc = zrt_http_server_run(s->srv, ws_handler, NULL);
    return NULL;
}

static int server_start(server_ctx *s) {
    s->srv = zrt_http_server_new(zs("127.0.0.1:0"), 2, 8);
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

/* ------------------------------------------------------------------------- */
/* Client helpers (raw TCP + WebSocket framing)                              */
/* ------------------------------------------------------------------------- */

static int net_recv_exact(int64_t fd, uint8_t *buf, size_t n) {
    size_t got = 0u;
    while (got < n) {
        int64_t r = zrt_net_recv(fd, buf + got, n - got);
        if (r <= 0) return 0;
        got += (size_t)r;
    }
    return 1;
}

static size_t build_client_frame(int mask, int32_t opcode, const uint8_t *payload,
                                 size_t len, uint8_t *out, size_t cap) {
    static const uint8_t mask_key[4] = {0x12u, 0x34u, 0x56u, 0x78u};
    size_t o = 0u;
    size_t i;
    if (cap < len + 14u) return 0u;
    out[o++] = (uint8_t)((len > 0u ? 0x80u : 0x80u) | (uint8_t)opcode);
    if (len <= 125u) {
        out[o++] = (uint8_t)((mask ? 0x80u : 0u) | (uint8_t)len);
    } else if (len <= 65535u) {
        out[o++] = (uint8_t)((mask ? 0x80u : 0u) | 126u);
        out[o++] = (uint8_t)((len >> 8) & 0xFFu);
        out[o++] = (uint8_t)(len & 0xFFu);
    } else {
        out[o++] = (uint8_t)((mask ? 0x80u : 0u) | 127u);
        for (i = 0; i < 8u; i++) out[o++] = (uint8_t)(((uint64_t)len >> (56u - 8u * i)) & 0xFFu);
    }
    if (mask) {
        memcpy(out + o, mask_key, 4u);
        o += 4u;
        for (i = 0; i < len; i++) out[o + i] = (uint8_t)(payload[i] ^ mask_key[i & 3u]);
        o += len;
    } else {
        memcpy(out + o, payload, len);
        o += len;
    }
    return o;
}

static size_t find_header_end(const char *buf, size_t len) {
    size_t i;
    for (i = 0; i + 4u <= len; i++) {
        if (memcmp(buf + i, "\r\n\r\n", 4u) == 0) return i + 4u;
    }
    return 0u;
}

/* Performs the HTTP upgrade handshake; returns the fd or -1. */
static int64_t ws_handshake(int port, const char *path, const char *key,
                            char *resp, size_t resp_cap, size_t *resp_len) {
    char req[512];
    int n;
    int64_t fd;
    size_t len = 0u;
    fd = zrt_net_connect(zs("127.0.0.1"), (uint16_t)port);
    if (fd < 0) return -1;
    n = snprintf(req, sizeof req,
                 "GET %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nUpgrade: websocket\r\n"
                 "Connection: Upgrade\r\nSec-WebSocket-Key: %s\r\n"
                 "Sec-WebSocket-Version: 13\r\n\r\n",
                 path, port, key);
    if (n <= 0 || zrt_net_send(fd, (uint8_t *)req, (size_t)n) != (int64_t)n) {
        (void)zrt_net_close(fd);
        return -1;
    }
    {
        char local_resp[2048];
        char *buf = resp != NULL && resp_cap > 0u ? resp : local_resp;
        size_t cap = resp != NULL && resp_cap > 0u ? resp_cap : sizeof local_resp;
        for (;;) {
            int64_t r;
            if (len + 2u >= cap) break;
            r = zrt_net_recv(fd, (uint8_t *)buf + len, cap - len - 1u);
            if (r <= 0) break;
            len += (size_t)r;
            buf[len] = '\0';
            if (find_header_end(buf, len) != 0u) break;
        }
        if (resp_len != NULL) *resp_len = len;
    }
    return fd;
}

/* Reads one server->client frame (must be unmasked). */
static int ws_read_server_frame(int64_t fd, uint8_t *payload, size_t cap,
                                int32_t *opcode, size_t *plen) {
    uint8_t h[2];
    size_t len;
    if (!net_recv_exact(fd, h, 2u)) return 0;
    if ((h[1] & 0x80u) != 0u) return 0; /* server frames must not be masked */
    *opcode = (int32_t)(h[0] & 0x0Fu);
    len = (size_t)(h[1] & 0x7Fu);
    if (len == 126u) {
        uint8_t e[2];
        if (!net_recv_exact(fd, e, 2u)) return 0;
        len = ((size_t)e[0] << 8) | (size_t)e[1];
    } else if (len == 127u) {
        uint8_t e[8];
        size_t i;
        uint64_t v = 0u;
        if (!net_recv_exact(fd, e, 8u)) return 0;
        for (i = 0; i < 8u; i++) v = (v << 8) | (uint64_t)e[i];
        len = (size_t)v;
    }
    if (len > cap) return 0;
    if (len > 0u && !net_recv_exact(fd, payload, len)) return 0;
    *plen = len;
    return 1;
}

/* Reads a close frame (opcode 8) and validates its code. */
static int ws_expect_close(int64_t fd, int expect_code) {
    uint8_t payload[16];
    int32_t opcode = 0;
    size_t len = 0u;
    if (!ws_read_server_frame(fd, payload, sizeof payload, &opcode, &len)) return 0;
    if (opcode != 8) return 0;
    if (len >= 2u) {
        int code = ((int)payload[0] << 8) | (int)payload[1];
        return code == expect_code;
    }
    return expect_code == 0;
}

/* ------------------------------------------------------------------------- */
/* Tests                                                                     */
/* ------------------------------------------------------------------------- */

static void test_accept_key(void) {
    zstr a = zrt_ws_accept_key(zs("dGhlIHNhbXBsZSBub25jZQ=="));
    check(zstr_eq(a, "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="),
          "ws: RFC 6455 accept key vector 1");
    a = zrt_ws_accept_key(zs("x3JJHMbDL1EzLkh9GBhXDw=="));
    check(zstr_eq(a, "HSmrc0sMlYUkAGmm5OPpG2HaGWk="),
          "ws: RFC 6455 accept key vector 2");
    a = zrt_ws_accept_key(zstr_make(NULL, 0u));
    check(a.ptr == NULL && a.len == 0u, "ws: empty key -> empty accept");
    a = zrt_ws_accept_key(zs(""));
    check(a.ptr == NULL && a.len == 0u, "ws: zero-length key -> empty accept");
}

static void test_error_names(void) {
    check(strcmp(zrt_error_name((uint32_t)ZRT_ERR_WS_PROTOCOL), "WsProtocol") == 0,
          "ws: error name WsProtocol");
    check(strcmp(zrt_error_name((uint32_t)ZRT_ERR_WS_TOOBIG), "WsTooBig") == 0,
          "ws: error name WsTooBig");
    check(strcmp(zrt_error_name((uint32_t)ZRT_ERR_WS_IO), "WsIo") == 0,
          "ws: error name WsIo");
    check(strcmp(zrt_error_name((uint32_t)ZRT_ERR_WS_CLOSED), "WsClosed") == 0,
          "ws: error name WsClosed");
}

static void test_invalid_handles(void) {
    uint8_t buf[8] = {0};
    int32_t opcode = 0;
    check(zrt_ws_send(-1, 1, buf, 1u) == (int64_t)ZRT_ERR_WS_IO,
          "ws: send on bad fd -> WsIo");
    check(zrt_ws_recv(-1, buf, sizeof buf, &opcode) == (int64_t)ZRT_ERR_WS_IO,
          "ws: recv on bad fd -> WsIo");
    check(zrt_ws_close(-1, 1000) == ZRT_ERR_WS_IO, "ws: close on bad fd -> WsIo");
    check(zrt_ws_send(0, 3, buf, 0u) == (int64_t)ZRT_ERR_WS_PROTOCOL,
          "ws: reserved opcode -> WsProtocol");
}

static void test_handshake_echo(server_ctx *srv) {
    const char *key = "dGhlIHNhbXBsZSBub25jZQ==";
    char resp[2048];
    size_t resp_len = 0u;
    int64_t fd = ws_handshake(srv->port, "/ws", key, resp, sizeof resp, &resp_len);
    uint8_t frame[512];
    uint8_t payload[256];
    int32_t opcode = 0;
    size_t plen = 0u;
    size_t flen;

    check(fd >= 0, "ws handshake: connected");
    if (fd < 0) return;
    check(resp_len > 0u, "ws handshake: response received");
    check(strstr(resp, "HTTP/1.1 101 Switching Protocols") != NULL,
          "ws handshake: 101 Switching Protocols");
    check(strstr(resp, "Upgrade: websocket") != NULL,
          "ws handshake: Upgrade header");
    check(strstr(resp, "Connection: Upgrade") != NULL,
          "ws handshake: Connection header");
    check(strstr(resp, "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=") != NULL,
          "ws handshake: Sec-WebSocket-Accept vector");

    /* text echo (client frame must be masked) */
    flen = build_client_frame(1, 1, (const uint8_t *)"hello ws", 8u, frame, sizeof frame);
    check(flen > 0u && zrt_net_send(fd, frame, flen) == (int64_t)flen,
          "ws echo: send masked text frame");
    check(ws_read_server_frame(fd, payload, sizeof payload, &opcode, &plen),
          "ws echo: read text echo");
    check(opcode == 1 && plen == 8u && memcmp(payload, "hello ws", 8u) == 0,
          "ws echo: text payload matches");

    /* binary echo */
    {
        uint8_t bin[4] = {0x00u, 0x01u, 0xFEu, 0xFFu};
        flen = build_client_frame(1, 2, bin, sizeof bin, frame, sizeof frame);
        check(flen > 0u && zrt_net_send(fd, frame, flen) == (int64_t)flen,
              "ws echo: send masked binary frame");
        check(ws_read_server_frame(fd, payload, sizeof payload, &opcode, &plen),
              "ws echo: read binary echo");
        check(opcode == 2 && plen == sizeof bin && memcmp(payload, bin, sizeof bin) == 0,
              "ws echo: binary payload matches");
    }

    /* ping -> server pong */
    flen = build_client_frame(1, 9, (const uint8_t *)"ping!", 5u, frame, sizeof frame);
    check(flen > 0u && zrt_net_send(fd, frame, flen) == (int64_t)flen,
          "ws ping: send masked ping");
    check(ws_read_server_frame(fd, payload, sizeof payload, &opcode, &plen),
          "ws ping: read pong");
    check(opcode == 10 && plen == 5u && memcmp(payload, "ping!", 5u) == 0,
          "ws ping: pong echoes payload (opcode 10)");

    /* close handshake */
    {
        uint8_t close_payload[2] = {0x03u, 0xE8u}; /* 1000 */
        flen = build_client_frame(1, 8, close_payload, 2u, frame, sizeof frame);
        check(flen > 0u && zrt_net_send(fd, frame, flen) == (int64_t)flen,
              "ws close: send masked close 1000");
    }
    check(ws_expect_close(fd, 1000), "ws close: server echoed close (1000)");
    {
        uint8_t b[16];
        int64_t r;
        int eof = 0;
        for (;;) {
            r = zrt_net_recv(fd, b, sizeof b);
            if (r == 0) {
                eof = 1;
                break;
            }
            if (r < 0) break;
        }
        check(eof, "ws close: connection EOF after close handshake");
    }
    check(zrt_net_close(fd) == 0, "ws close: client close");
}

static void test_protocol_errors(server_ctx *srv) {
    /* Unmasked client frame -> WsProtocol (server replies close 1002). */
    {
        int64_t fd = ws_handshake(srv->port, "/ws", "dGhlIHNhbXBsZSBub25jZQ==", NULL, 0u, NULL);
        uint8_t hdr[2] = {0x81u, 0x00u}; /* FIN|text, len 0, MASK=0 */
        check(fd >= 0, "ws protocol: connected (unmasked)");
        if (fd >= 0) {
            check(zrt_net_send(fd, hdr, 2u) == 2, "ws protocol: send unmasked frame");
            check(ws_expect_close(fd, 1002), "ws protocol: server close 1002 on unmasked frame");
            (void)zrt_net_close(fd);
        }
    }
    /* Fragmented frame (FIN=0) -> WsProtocol (close 1002). */
    {
        int64_t fd = ws_handshake(srv->port, "/ws", "dGhlIHNhbXBsZSBub25jZQ==", NULL, 0u, NULL);
        uint8_t hdr[2] = {0x01u, 0x80u}; /* FIN=0|text, MASK=1, len 0 */
        check(fd >= 0, "ws protocol: connected (fragmented)");
        if (fd >= 0) {
            check(zrt_net_send(fd, hdr, 2u) == 2, "ws protocol: send fragmented frame header");
            check(ws_expect_close(fd, 1002), "ws protocol: server close 1002 on FIN=0");
            (void)zrt_net_close(fd);
        }
    }
    /* Payload > 1 MiB -> WsTooBig (close 1009). Send only the 10-byte header. */
    {
        int64_t fd = ws_handshake(srv->port, "/ws", "dGhlIHNhbXBsZSBub25jZQ==", NULL, 0u, NULL);
        uint8_t hdr[10];
        size_t i;
        uint64_t len = (uint64_t)ZRT_WS_MAX_PAYLOAD + 1024u;
        check(fd >= 0, "ws toobig: connected");
        if (fd >= 0) {
            hdr[0] = 0x81u; /* FIN|text */
            hdr[1] = 0x80u | 127u;
            for (i = 0; i < 8u; i++) hdr[2u + i] = (uint8_t)((len >> (56u - 8u * i)) & 0xFFu);
            check(zrt_net_send(fd, hdr, sizeof hdr) == (int64_t)sizeof hdr,
                  "ws toobig: send 2 MiB frame header");
            check(ws_expect_close(fd, 1009), "ws toobig: server close 1009");
            (void)zrt_net_close(fd);
        }
    }
}

static void test_bad_upgrade(server_ctx *srv) {
    char req[256];
    char resp[1024];
    int64_t fd;
    size_t len = 0u;
    int n;
    fd = zrt_net_connect(zs("127.0.0.1"), (uint16_t)srv->port);
    check(fd >= 0, "ws bad upgrade: connected");
    if (fd < 0) return;
    n = snprintf(req, sizeof req, "GET /wsbad HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
    check(n > 0 && zrt_net_send(fd, (uint8_t *)req, (size_t)n) == (int64_t)n,
          "ws bad upgrade: request sent");
    for (;;) {
        int64_t r;
        if (len + 2u >= sizeof resp) break;
        r = zrt_net_recv(fd, (uint8_t *)resp + len, sizeof resp - len - 1u);
        if (r <= 0) break;
        len += (size_t)r;
        resp[len] = '\0';
    }
    check(strstr(resp, "HTTP/1.1 400") != NULL,
          "ws bad upgrade: take_conn before upgrade -> 400 response");
    (void)zrt_net_close(fd);
}


/* Regression: when the handler sets Upgrade/Connection/Sec-WebSocket-Accept
 * itself, the 101 response must carry the handler's headers (not drop them). */
static void test_manual_upgrade_headers(server_ctx *srv) {
    char resp[2048];
    size_t resp_len = 0u;
    int64_t fd = ws_handshake(srv->port, "/wsheaders", "dGhlIHNhbXBsZSBub25jZQ==",
                              resp, sizeof resp, &resp_len);
    uint8_t frame[64];
    uint8_t payload[16];
    int32_t opcode = 0;
    size_t plen = 0u;
    size_t flen;

    check(fd >= 0, "ws manual headers: connected");
    if (fd < 0) return;
    check(strstr(resp, "HTTP/1.1 101 Switching Protocols") != NULL,
          "ws manual headers: 101 status line");
    check(strstr(resp, "Upgrade: websocket") != NULL,
          "ws manual headers: handler Upgrade header preserved");
    check(strstr(resp, "Connection: Upgrade") != NULL,
          "ws manual headers: handler Connection header preserved");
    check(strstr(resp, "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=") != NULL,
          "ws manual headers: handler Sec-WebSocket-Accept preserved");
    flen = build_client_frame(1, 1, (const uint8_t *)"hdr", 3u, frame, sizeof frame);
    check(flen > 0u && zrt_net_send(fd, frame, flen) == (int64_t)flen,
          "ws manual headers: send masked text");
    check(ws_read_server_frame(fd, payload, sizeof payload, &opcode, &plen) &&
              opcode == 1 && plen == 3u && memcmp(payload, "hdr", 3u) == 0,
          "ws manual headers: echo works after manual 101");
    {
        uint8_t close_payload[2] = {0x03u, 0xE8u};
        flen = build_client_frame(1, 8, close_payload, 2u, frame, sizeof frame);
        check(flen > 0u && zrt_net_send(fd, frame, flen) == (int64_t)flen,
              "ws manual headers: send close 1000");
    }
    check(ws_expect_close(fd, 1000), "ws manual headers: server close echo");
    (void)zrt_net_close(fd);
}

int main(void) {
    server_ctx srv;
    test_accept_key();
    test_error_names();
    test_invalid_handles();
    check(server_start(&srv), "ws: HTTP server started");
    if (srv.srv != 0u) {
        test_handshake_echo(&srv);
        test_protocol_errors(&srv);
        test_bad_upgrade(&srv);
        test_manual_upgrade_headers(&srv);
        server_stop(&srv);
        check(srv.rc == 0, "ws: server stopped gracefully");
    }
    printf("zrt ws tests: %d checks, %d failures\n", g_checks, g_failures);
    return g_failures == 0 ? 0 : 1;
}

# RFC-0063: TLS 1.3 客户端握手（真实互操作）+ `main` 返回值即退出码

- 状态：**已实现（M3-48，2026-11-09）**
- 关联规范：§18.2（传输安全/HTTPS 客户端）、§10.2（HTTP 客户端 TLS）、§16.1（CLI 退出码）
- 前置：RFC-0057..0062（TLS 地基六件套 + X.509 解析）

## 1. TLS 1.3 客户端（新模块 `std/tls13_client.z`）

**能力**：完整的 1-RTT 客户端握手 + 应用数据收发。

1. ClientHello：`legacy_version=0x0303`、32B random、32B legacy_session_id、
   cipher_suites `[0x1301 (AES-128-GCM-SHA256), 0x1303 (ChaCha20-Poly1305-SHA256)]`、
   `compression=[null]`、扩展 `server_name`(SNI) / `supported_groups`(x25519) /
   `signature_algorithms`(4 项) / `supported_versions`(TLS1.3) / `key_share`(x25519)；
2. ServerHello 解析：取出 cipher_suite 与 server key_share（x25519 公钥）；
   不支持的套件/曲线 → 明确失败；
3. X25519 ECDH + RFC 8446 §7.1 密钥调度（early/derived/handshake → c_hs/s_hs →
   key/iv/finished_key）；
4. 解密服务器加密握手消息（EncryptedExtensions / Certificate / CertificateVerify /
   Finished），跨记录累积并按 4 字节握手头切分；
5. **校验 server Finished**（`HMAC(server_finished_key, transcript_hash)`，常数时间比较）；
6. 发送 client Finished；派生应用密钥（c ap / s ap）；
7. `client_write` / `client_read`：应用数据分片加密、记录解密、alert 处理。

**关键实现细节（修掉的两个真实 bug）**：
- **dummy ChangeCipherSpec 是明文记录**：中间盒兼容模式下服务器会在握手密钥生效后继续发送
  `type=20` 的明文 CCS。首版把每条记录都送去解密，导致 CCS 解密失败（err=32）；
  修复后 CCS 不参与解密、**也不消耗 AEAD 序号**（此前误加 1，导致后续记录用错 nonce）。
- 记录解密后用「尾部 padding 归零 + 最后一字节为内层 content type」的方式取内层类型；
  5 字节记录头作为 AEAD 的 AAD。

**验证方式（真实互操作，非自造向量）**：`tests/tls13/run.sh`
1. 用 openssl 现场生成 ECDSA P-256 自签证书，启动 `openssl s_server -tls1_3 -www`；
2. Z 客户端完成握手（协商到 `cipher=4865` = TLS_AES_128_GCM_SHA256）+ 发送
   `GET / HTTP/1.0` + 解密响应，断言首行 `HTTP/1.0 200 ok`（**3 次全部通过，输出逐字节一致**）；
3. 对「非 TLS 端点」握手必须失败（打印 `fail=2` 并 **exit 1**）。

逐字节交叉验证（排障过程中记录）：ClientHello/ServerHello 字节、ECDH 共享密钥、
`SHA256(CH‖SH)` transcript hash、`s hs traffic` 派生的 key/iv —— 全部与 Python
（`cryptography` 的 X25519 + 手写 RFC 8446 §7.1）逐字节一致，说明密钥调度实现正确。

**限制（必须知道，M4 才能用于生产）**：
- **不校验证书链与主机名**（`std/x509.z` 只做结构解析，无签名验证/信任锚）→
  仅服务器 Finished 校验（证明对端持有握手密钥，可防被动窃听者伪造记录，但**不防主动 MITM**）；
- 无 ALPN（不发 ALPN 扩展）、无会话票据/0-RTT、无 KeyUpdate 消息收发（只有 secret 前进原语）、
  无 secp256r1（仅 x25519）、无记录层分片重组的超长消息（>64KiB 握手消息会被拒绝）。

## 2. `main` 返回值即进程退出码（`codegen_c.zig`）

发现并修复：`fn main() -> i32 { return 1; }` 此前**退出码恒为 0**——入口包装对非 void/非
error-union 的 main 直接 `(void)z_main();` 并 `return 0;`，返回值被丢弃。这与 §16.1
「CLI 退出码」约定不符（也让「失败必须非 0」的 e2e 断言无法用返回值表达）。

- `.int`（含 `i32/usize` 等）→ `int z_main_rc = (int)z_main(); zrt_flush(); return z_main_rc;`
- `.bool_` → `return z_main_rc ? 0 : 1;`
- 其余（void / 其它标量）保持 0。
- error-union main 的既有语义（未捕获错误 → 打印 + exit 1）不变。

回归：全部既有 e2e（49 正向 + 71 负向）、26 个专项 e2e、`./z test std` 全部保持绿色。

## 3. 门禁

- `zig build test` rc=0；run.sh **49/49 + 71/71**；`./z test std` **47**；tests/tls13 **4/4**；
  fmt / docs / lint / coverage / code_size 全绿（数字见提交信息）。

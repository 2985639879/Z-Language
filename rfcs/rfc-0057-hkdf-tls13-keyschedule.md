# RFC-0057: HKDF-SHA256 + TLS 1.3 密钥调度基础（§18.2 安全 / TLS 路线图第一步）

- 状态：**已实现地基（M3-40，2026-11-08）；完整 TLS 1.3 握手（X25519/AEAD/证书/记录层）为 M4**
- 关联规范：§18.2（传输安全）、§10.2（HTTP 客户端/服务端 TLS）、§13.3（注册表 TLS）
- 前置：RFC-0021/0027（crypto SHA-256/HMAC 基元）

## 1. 交付内容（std/crypto.z）

| API | 说明 |
|---|---|
| `crypto_hkdf_extract(salt, ikm, out)` | RFC 5869 §2.2：`PRK = HMAC-SHA256(salt, IKM)`；空 salt 按 RFC 用 32 个零字节 |
| `crypto_hkdf_expand(prk, info, out, out_len) -> bool` | RFC 5869 §2.3：`T(i) = HMAC(PRK, T(i-1)‖info‖i)`；拒绝 `out_len==0`、`>255*32`、`info>128B` |
| `crypto_tls13_expand_label(secret, label, ctx, out, len) -> bool` | RFC 8446 §7.1 `HkdfLabel = uint16(len) ‖ uint8(labelLen) ‖ "tls13 "+label ‖ uint8(ctxLen) ‖ ctx` |
| `crypto_tls13_early_secret(psk, out)` | `HKDF-Extract(0, PSK)` |
| `crypto_tls13_derive_secret(secret, label, transcript_hash, out)` | `Expand-Label(secret, label, Transcript-Hash, 32)`；要求 32 字节 hash |

## 2. 证据（RFC 向量）

- `./z test std/crypto.z` → **12 passed**，含：
  - **RFC 5869 A.1**（`PRK=077709362c2e32df…`，`OKM=3cb25f25faacd57a…5b887185865`）✔
  - **RFC 5869 A.3**（空 salt/info：`PRK=19ef24a32c717b16…`，`OKM=8da4e775a563c18f…aa4b61a96c8`）✔
  - **HkdfLabel 结构等价性**（`crypto_tls13_expand_label(secret,"derived","")` 与手工构造的
    `0020 0d "tls13 derived" 00` 走 `crypto_hkdf_expand` 结果逐字节相同）✔
  - **RFC 8448 §3 早期密钥调度**：`early_secret(HKDF-Extract(0, PSK=0*32)) =
    33ad0a1c607ec03b09e6cd9893680ce210adf300aa1f2660e1b22e10f170f92a`，
    `derived = Expand-Label(early_secret, "derived", SHA256("")) =
    6f2615a108c702c5678f54fc9dbab69716c076189c48250cebeac3576c3611ba` ✔
  - 边界：`out_len=0`、`>255*32`、`info=129B` 全部拒绝 ✔
- e2e `tests/cases/tls13_key_schedule.z`：编译运行输出
  `early=33ad0a1c…`、`derived=6f2615a1…`、`ok`（与 `.expected` 逐字节一致）→ run.sh **42/42 正向**。

## 3. 实现注意事项（踩坑记录）

- Z 的指针**索引写入**必须写成 `*(p + i) = v`（`p[i] = v` 对 `*mut u8` 报 E0202）；这也是
  `std/log.z`/`std/crypto.z` 既有代码的写法。
- 手工抄写 SHA-256 字节容易出错：测试改为在 Z 内调用 `crypto_sha256("")` 计算 Transcript-Hash，
  避免硬编码错误（首版手抄导致 derived 断言失败，已定位是测试数据而非实现问题）。

## 4. 限制 / 后续（M4）

- **未实现**：X25519 密钥交换、AES-128-GCM / ChaCha20-Poly1305 AEAD、Certificate/Finished 校验、
  TLS 记录层（RFC 8446 §5）、`z build --tls`/`ZRegistry` TLS、ALPN、会话票据/0-RTT、OCSP。
- 因此 §18.2 的 TLS **端到端仍未达成**：本 RFC 只交付密码学地基（密钥调度），文档与矩阵保持一致。

## 5. 门禁

- `zig build test` rc=0；run.sh **42/42 + 71/71**；`./z test std` 42；observability 21×3；
  testing 17/17；fmt **238 文件**；docs_check PASS；coverage gate PASS；code_size PASS；
  lint gate 48 文件 0 error/24 warning。

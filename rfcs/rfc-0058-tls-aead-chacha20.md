# RFC-0058: TLS 1.3 密码套件地基 II —— ChaCha20-Poly1305 AEAD（§18.2）

- 状态：**已实现（M3-41，2026-11-08）；TLS 记录层/握手/X25519/AES-GCM 仍为 M4**
- 关联规范：§18.2（传输安全）、§10.2（HTTP TLS）
- 前置：RFC-0057（HKDF + TLS 1.3 密钥调度）

## 1. 交付内容（新模块 `std/tls.z`）

| API | 说明 |
|---|---|
| `tls_chacha20_block(key, counter, nonce, out)` | RFC 8439 §2.3 ChaCha20（20 轮）单块密钥流 |
| `tls_chacha20_xor(key, counter, nonce, in, out, len)` | 流加/解密（支持就地） |
| `tls_poly1305(key, msg, len, tag)` | RFC 8439 §2.5 Poly1305（26-bit limb，poly1305-donna 写法，仅 u64 运算） |
| `tls_aead_encrypt(key, nonce, aad, aad_len, pt, len, out)` | RFC 8439 §2.8 AEAD_CHACHA20_POLY1305（`out` 长度 `len+16`） |
| `tls_aead_decrypt(...)` | 常数时间 tag 比较；失败 `error.auth_failed` 且不输出明文 |

- 约束：AAD ≤ 256B、明文 ≤ 4096B（MAC 缓冲按需 `@alloc`）；nonce 12B、key 32B。

## 2. 证据（RFC 8439 官方向量，全部逐字节一致）

- `./z test std/tls.z` → **4 passed**：
  - **§2.4.2** ChaCha20 块：`key=00..1f`、`nonce=000000000000004a00000000`、`counter=1` →
    `224f51f3401bd9e1…c07d41b7` ✔
  - **§2.5.2** Poly1305：`tag=a8061dc1305136c6c22b8baf0c0127a9` ✔
  - **§2.8.2** AEAD：114B 明文 + 12B AAD → 密文 `d31a8d34…b64b6116`、tag
    `1ae10b594f09e26a7e902ecbd0600691`；解密还原明文 ✔
  - 篡改 tag 单 bit → `auth_failed` ✔
- e2e `tests/cases/tls_aead_chacha20.z`：输出 `cipher+tag=(RFC 密文+tag)`、`plain=(原文 hex)`、
  `tamper=rejected`，与 `.expected` 逐字节一致 → run.sh **43/43 正向**。

## 3. 实现中记录的 Z 语言约束（重要）

- **「通过指针写内联数组元素」代码生成不生效**：`fn qr(x: *mut [16]u32)` 里 `(*x)[i] = v` 不会写回
  （与 M3-31 `std/gui` 的 Node 字段问题同源）。因此 ChaCha20 的 quarter-round 改为
  **按值传入/返回 `[16]u32`**（64B 拷贝），Poly1305/状态机均只对**局部数组**直接索引。
- 指针偏移写必须写 `*(p + i) = v`（`p[i] = v` 对 `*mut u8` 报 E0202）。
- 数组字面量必须精确给出全部元素（`[N]u8{...}` 少一个即 E0202），测试用 Python 生成。
- 函数内只能用 `let`（`const` 仅顶层）；`if` 表达式两分支类型必须一致（`{ avail } else { 16 as usize }`）。

## 4. 限制 / 后续（M4）

- **仍未实现**：X25519（RFC 7748）密钥交换、AES-128-GCM、TLS 记录层（RFC 8446 §5）、
  ClientHello/ServerHello/Finished 握手状态机、证书链校验、ALPN、会话票据/0-RTT、OCSP。
- 因此 **§18.2 TLS 端到端仍未达成**：当前只有密钥调度（RFC-0057）+ AEAD 套件（本 RFC）两块地基，
  矩阵与文档均按此如实标注。

## 5. 门禁

- `zig build test` rc=0；run.sh **43/43 + 71/71**；`./z test std` **43**；observability 21×3；
  testing 17/17；fmt **240 文件**；docs_check PASS；coverage gate PASS；code_size PASS；
  lint gate 48 文件 0 error/24 warning。

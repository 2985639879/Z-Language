# RFC-0059: TLS 1.3 密码套件地基 III —— AES-128-GCM（§18.2）

- 状态：**已实现（M3-42，2026-11-08）；TLS 记录层/握手/X25519 仍为 M4**
- 关联规范：§18.2（传输安全）、§10.2（HTTP TLS）
- 前置：RFC-0057（HKDF 密钥调度）、RFC-0058（ChaCha20-Poly1305）

## 1. 交付内容（`std/tls.z` 追加）

| API | 说明 |
|---|---|
| `tls_aes128_expand_key(key, rk)` | FIPS-197 AES-128 密钥扩展（11 轮密钥 = 176B） |
| `tls_aes128_encrypt_block(rk, src, out)` | AES-128 单块加密 |
| `tls_gf128_mul(x, y, out)` / `tls_ghash(h, data, len, out)` | GF(2^128) carry-less 乘（位级）与 GHASH |
| `tls_gcm_encrypt(key, iv, aad, aad_len, pt, len, out)` | AES-128-GCM：`out` = 密文 ‖ 16B tag |
| `tls_gcm_decrypt(...)` | 常数时间 tag 校验；失败 `error.auth_failed`、不输出明文 |

- 约束：96-bit IV、AAD ≤ 256B、明文 ≤ 4096B（MAC 缓冲按需 `@alloc`）。

## 2. 证据（10 个 `std/tls.z` 单测，含权威向量）

- **FIPS-197**：key `000102…0f`、PT `00112233…ff` → `69c4e0d86a7b0430d8cdb78070b4c55a` ✔
- **GCM 单块（key=0、IV=0、PT=0）** → CT `0388dace60b6a392f328c2b971b2fe78`、
  tag `ab6e47d42cec13bdf53a67b21257bddf` ✔
- **GCM + 16B 零 AAD** → tag `d24e503a1bb037071c71b35d987b8657` ✔（AAD 参与 GHASH）
- **GCM 64B 多块** → 密文 64B + tag `a25c524b069089f1674445d64e18c4f5` ✔
- **GCM 60B 明文 + 20B AAD**（多块 CTR + AAD）→ `…bc457d5bf5a222ecb38d9bc6ce0be3b58e` ✔
- **篡改 tag** → `auth_failed` ✔；ChaCha20-Poly1305 的 4 个 RFC 8439 用例继续通过（合计 10 通过）
- 向量来源：本地 `cryptography`(OpenSSL) 交叉生成，测试文件内注明可复现命令。
- e2e `tests/cases/tls_aes_gcm.z`：输出 `gcm16=`/`plain16=`/`gcm60aad20=`/`tamper=rejected`，
  与 `.expected` 逐字节一致 → run.sh **44/44 正向**。

## 3. 关键实现记录（Z 语言约束与 GCM 细节）

1. **`(*st)[i] = v`（指针写内联数组元素）在 Z 当前 codegen 下无效** —— AES 的
   `add_round_key/sub_shift/mix_columns` 全部改为**按值传入/返回 `[16]u8`**（与 RFC-0058 的
   ChaCha20 QR 同一处理）。
2. **GCM 长度块**必须写成 `uint64(AAD_bits) ‖ uint64(CT_bits)`（各自大端，高 32 位在前）。
   首版把 32 位值放在了 64 位字段的高半部分，导致 tag 全错（其余部分均正确）——已修复。
3. 函数体内只能用 `let`；`if` 两分支类型必须一致；数组字面量必须给全每个元素（测试用脚本生成）。

## 4. 限制 / 后续（M4）

- **仍未实现**：X25519（RFC 7748）、TLS 记录层（RFC 8446 §5）、ClientHello/ServerHello/Finished
  握手状态机、证书链校验、ALPN、会话票据/0-RTT、OCSP。
- 因此 **§18.2 TLS 端到端仍未达成**：现有三块地基 = 密钥调度（RFC-0057）+ ChaCha20-Poly1305
  （RFC-0058）+ AES-128-GCM（本 RFC），矩阵与 compliance-report 按此如实标注。

## 5. 门禁

- `zig build test` rc=0；run.sh **44/44 + 71/71**；`./z test std` 44；observability 21×3；
  testing 17/17；fmt **242 文件**；docs_check PASS；coverage gate PASS；code_size PASS；
  lint gate 49 文件 0 error/24 warning。

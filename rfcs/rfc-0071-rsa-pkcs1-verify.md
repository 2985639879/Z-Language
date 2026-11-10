# RFC-0071: RSA 验签（PKCS#1 v1.5 + SHA-256）

- 状态：**已实现（M3-56，2026-11-09）**
- 关联规范：§18.2（传输安全/证书链）
- 前置：RFC-0070（路径约束 + 系统 CA bundle）

## 1. `std/rsa.z`（新模块）

| 层 | 实现 |
|---|---|
| 大整数 | `[64]u32` 小端（**最多 2048 bit**）；`rsa_cmp`/`rsa_add_raw`/`rsa_sub_raw`/`rsa_add_mod` |
| 乘法 | schoolbook 64×64 → 128 limb（u64 累加；`(2^32−1)² + 2(2^32−1) = 2^64−1` 恰好不溢出） |
| 约简 | **逐位「加倍取模 + 加位取模」**（`r = add_mod(r,r,m)`；`bit=1` 再 `add_mod(r,1,m)`），只用已验证的模加 |
| 模幂 | 平方-乘（从指数最高位起） |
| 公钥解析 | `rsa_parse_public_key`：PKCS#1 `SEQUENCE{ INTEGER n, INTEGER e }`，支持多字节 DER 长度、剥离前导 0 |
| 验签 | `rsa_verify_pkcs1_sha256`：`m = s^e mod n`，校验 `EM = 00 01 FF…FF 00 ‖ DigestInfo(SHA-256) ‖ hash`（PS ≥ 8 字节） |
| 诊断 | `rsa_verify_debug` 返回失败步骤（1 公钥 / 2 长度 / 3 s≥n / 4 EM 头 / 5 PS / 6 总长 / 7 DigestInfo / 8 摘要） |

**排障记录（真实 bug）**：初版 `mul_n`/`reduce_n`（手写移位 + 条件减）在 2048 位向量上错误——
`4^13 mod 497` 通过但 `3^1000 mod (2^127−1)` 失败；改为「只用 `add_mod` 逐位加倍」后与 Python
逐字节一致。另修复 RSA 公钥 INTEGER 长度解析（2048 位模长需 2 字节长度，初版按单字节解析）。

## 2. `std/x509.z` 变化

- `x509_sig_kind`：识别 `ecdsa-with-SHA256` 与 `sha256WithRSAEncryption`（其余 → OTHER）；
- `x509_verify_sig_with`：按算法分派到 P-256 或 RSA PKCS#1 v1.5（1 有效 / 0 无效 / -2 不支持）；
- `x509_issued_by` 与 `x509_verify_issued_by` 均改用它 → **RSA CA 签发的证书现在能进链**。

## 3. 证据

- `./z test std/rsa.z` → **3 passed**：`4^13 mod 497 = 445`；`3^1000 mod (2^127−1)` 与 Python
  逐字节一致（16 字节）；非 SEQUENCE/截断输入被拒绝（公钥解析失败 + 验签 false）。
- `./z test std/x509.z` → **11 passed**，其中新增 `x509_test_rsa_chain`（openssl 现场生成的
  RSA 2048 根 + 叶）：`x509_sig_kind == RSA_SHA256`、`is_rsa && !is_ec`、`issued_by == 1`、
  `verify_issued_by == OK`、篡改签名 → `BAD_SIG`。
- `tests/tls13` → **15/15**，其中新增：**RSA 根签发 ECDSA 叶证书**
  （`sha256WithRSAEncryption`），客户端只钉 RSA 根 PEM → `cert_chain=1` + `cert_verify=1` +
  `HTTP/1.0 200 ok`。

## 4. 限制（M4）

- **仅 PKCS#1 v1.5 + SHA-256 验签**：TLS 1.3 的 RSA **CertificateVerify 必须用 PSS**，
  未实现 → RSA 叶证书的握手仍会得到 `cert_verify=-1`（因此本 RFC 的 e2e 用「RSA 根 + ECDSA 叶」）；
- 不支持 SHA-1/SHA-384/SHA-512、不支持签名/解密、不支持 > 2048 bit 模数；
- 非恒定时间；无 CRL/OCSP；无 TLS 服务端。

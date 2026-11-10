# RFC-0072: RSA-PSS 验签原语（SHA-256 / MGF1，salt=32）

- 状态：**原语已实现并单测通过（M3-57，2026-11-09）；TLS 1.3 RSA CertificateVerify 接线仍未通过，见 §4**
- 关联规范：§18.2
- 前置：RFC-0071（RSA PKCS#1 v1.5 验签）

## 1. `std/rsa.z` 新增

`rsa_verify_pss_sha256(pub_der, pub_len, sig, sig_len, msg, msg_len) -> bool`：
完整实现 EMSA-PSS-VERIFY（RFC 8017 §9.1.2）

1. `m = s^e mod n` → `EM`（长度 = 模长）；
2. 末字节必须 `0xBC`，最高位必须为 0；
3. `H = EM[len-33 .. len-2]`，`maskedDB = EM[0 .. len-33]`；
4. `DB = maskedDB XOR MGF1-SHA256(H, len(maskedDB))`，清除最高位；
5. 校验 `DB = 0x00… 0x01 ‖ salt`（salt 长度 32，**分隔字节在 `db_len-slen-1`**）；
6. `H' = SHA256(0x00×8 ‖ SHA256(msg) ‖ salt)`，与 `H` 比较。

排障记录：初版把分隔字节 0x01 找在 `db_len-slen`（多算了 1 字节），用 Python 独立复算 DB 后
定位并修正为 `db_len-slen-1`。

## 2. 证据（`./z test std/rsa.z` → **4 passed**）

- `rsa_test_small_modexp`：`4^13 mod 497 = 445`；
- `rsa_test_big_modexp`：`3^1000 mod (2^127−1)` 与 Python 逐字节一致（覆盖 2048 位模乘/约简）；
- `rsa_test_reject_short_key`：畸形输入被拒绝；
- **`rsa_test_pss_sha256`**：用 openssl 生成的真实 RSA-2048 证书公钥（PKCS#1 DER）验证
  `openssl pkeyutl -sign -rawin -digest sha256 -pkeyopt rsa_padding_mode:pss
  -pkeyopt rsa_pss_saltlen:32` 产出的 PSS 签名 → **通过**；篡改消息 1 bit → **失败**。

## 3. `std/tls13_client.z` 变化（接线，尚未通过）

`verify_certificate_verify` 现接受算法 `0x0403`（ECDSA）与 `0x0804`（`rsa_pss_rsae_sha256`），
并对 RSA 走 `rsa_verify_pss_sha256`（待签内容为 130 字节的握手上下文串）。

## 4. 未完成（下一步，如实记录）

用 `openssl s_server`（RSA 叶证书）实测：`cert_chain=1`（RSA 链验证已可用）、
但 `cert_verify=0` —— PSS 原语单独用同一张证书的公钥验证 openssl 签名是通过的，
说明失败在 TLS 接线的**数据传递**（`rsa_spki` 指针/长度或 sig 切片），而非算法本身；
调试输出显示 `cert_pub_ok=1 / is_rsa=1 / spki_len=270`。下一步：把 CV 的 spki 字节与
签名切片导出，与 openssl 直接验证的结果逐字节比对。

因此当前状态：**RSA 签发的证书链可以验证（RFC-0071）；RSA 叶证书的握手仍会被严格模式拒绝**
（`cert_verify` 非 1）。ECDSA 叶证书路径（含 ECDSA 根、RSA 根签发）完全可用。

## 5. 门禁

`zig build test` rc=0；run.sh 49/49+71/71；`./z test std` 49；tests/tls13 **15/15**；
fmt 254 文件；docs/lint/coverage 全绿。

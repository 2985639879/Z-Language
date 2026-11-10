# RFC-0067: P-256 ECDSA 验签 + TLS 1.3 CertificateVerify 校验

- 状态：**已实现（M3-52，2026-11-09）**
- 关联规范：§18.2（传输安全/证书与握手校验）
- 前置：RFC-0062（X.509 解析）、RFC-0063（TLS 1.3 客户端）、RFC-0064（主机名/有效期）、
  RFC-0066（签名字节范围）

## 1. `std/p256.z`（新模块）

NIST P-256 / secp256r1 的 ECDSA 验签，全部用 32-bit limb（Z 无 `u128`）：

| 层 | 实现 |
|---|---|
| 大整数 | `[8]u32` 小端；`u256_cmp`、`add_mod`、`sub_mod`（进位/借位敏感） |
| 模乘 | 8×8 limb 乘积（16 limb）+ **逐位「加倍取模 + 加位取模」约简**（只用已验证的 `add_mod`，避免手写移位进位） |
| 模幂 / 模逆 | 平方-乘；费马小定理 `a^(m-2) mod m` |
| 点运算 | Jacobian 坐标：`pt_double`（a=−3 公式）、`pt_add`、`pt_mul`（double-and-add）、`pt_to_affine` |
| 验签 | `p256_ecdsa_verify`：r,s∈[1,n−1] → 公钥在曲线上（y²=x³−3x+b）→ `w=s⁻¹`、`u1=e·w`、`u2=r·w` → `R=u1·G+u2·Q` → `R.x mod n == r` |
| 便捷 | `p256_mul_base`、`p256_mul_point`、`p256_encode`、`p256_p/n/gx/gy` 常量 |

排障记录（真实 bug，逐个用 Python 交叉验证定位）：
1. `reduce512` 忽略左移溢出位 → 大数模乘错误（小数值测试通过，掩盖了问题）；
2. 改用「加倍取模 + 加位取模」后模乘与 Python 逐字节一致；
3. `pt_double` 的 `alpha = 3(X−δ)(X+δ)` 初版算成 `4X(X−δ)`（x 错）；
4. `8γ²` 只做了两次翻倍（得 `4γ²`），y 错、x 对 —— 逐层打印中间量并与 Python 对齐后定位。

## 2. TLS 1.3 CertificateVerify（`std/tls13_client.z`）

- Certificate 消息中取首张证书的 SPKI 公钥（`0x04‖X‖Y`，仅 EC）；
- CertificateVerify 消息（type 15）：`algorithm` 必须为 `ecdsa_secp256r1_sha256 (0x0403)`，
  待签内容 = `64×0x20 ‖ "TLS 1.3, server CertificateVerify" ‖ 0x00 ‖ transcript_hash`，
  摘要 SHA-256；**TLS 1.3 的 ECDSA 签名是 DER 编码的 ECDSA-Sig-Value**（不是 r‖s，
  首版按 64 字节裸 r‖s 解析得到 `cert_verify=-1`，改用 `x509_ecdsa_sig_split` 后通过）；
- 结果写入 `Conn.cert_verify`（1 通过 / 0 失败 / -1 算法不支持 / -2 未收到），
  访问器 `client_cert_verify_ok`；
- **严格模式**现在要求 `cert_seen==1 && cert_host==1 && cert_time==1 && cert_verify==1`，否则拒绝（`err=5`）。

## 3. 证据

- `./z test std/p256.z` → **3 passed**：
  1. `2G` 与 NIST 已知向量逐字节一致（x/y 各 32 字节）；
  2. `12345·G` 与 Python `cryptography` 逐字节一致（覆盖点加 + 点倍）；
  3. 拒绝用例：`r=0`、`s=0`、公钥不在曲线上 → 全部返回 false。
- `./z test std/x509.z` → **7 passed**（含 DER ECDSA 签名拆分与真实证书字节范围）。
- 真实证书验签（M3-52 手工验证脚本）：对 openssl 生成的 ECDSA P-256 自签证书，
  `SHA256(tbsCertificate)` + 证书签名 → `verify=1`；篡改摘要 1 bit → `tampered=0`。
- `tests/tls13` → **8/8**：与 `openssl s_server -tls1_3` 真实互操作，输出包含
  `cipher=4865  cert_seen=1  cert_host=1  cert_time=1  cert_verify=1  alpn=http/1.1`
  与 `http_ok=HTTP/1.0 200 ok`（3 次逐字节一致）；主机名不匹配被识别；严格模式拒绝；
  服务器无 ALPN 时 `alpn=` 且成功；非 TLS 端点 `fail=2`。

## 4. 现状的安全含义（重要）

`cert_verify=1` 证明**对端持有该证书的私钥**；配合主机名匹配，攻击者在**没有该域名有效证书**时
无法通过严格模式。因此在 `tls13_connect_strict` + 由调用方确认证书来源可信（例如自签测试证书
的指纹白名单）时，连接具备实际抗 MITM 能力。

**仍未实现（M4）**：
- **证书链与信任锚**：不校验签发者签名链、不内建 CA 根证书 → 客户端**无法判断一张证书是否
  由公共 CA 签发**，因此仍**不可直接用于生产**（需要调用方做指纹/证书来源校验）；
- 签名算法仅支持 `ecdsa_secp256r1_sha256`；RSA（PKCS#1 v1.5 / PSS）证书与
  `ecdsa_secp384r1_sha256` 未实现（遇到会得到 `cert_verify=-1`）；
- 标量乘非恒定时间；无 CRL/OCSP；无 TLS 服务端。

## 5. 门禁

- `zig build test` rc=0；run.sh **49/49 + 71/71**；`./z test std` 48；tests/tls13 **8/8**；
  fmt / docs / lint / coverage / code_size 全绿（数字见提交信息）。

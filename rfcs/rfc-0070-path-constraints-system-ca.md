# RFC-0070: 路径约束（BasicConstraints/KeyUsage/pathLen）+ 系统 CA bundle

- 状态：**已实现（M3-55，2026-11-09）**
- 关联规范：§18.2（传输安全/证书链）
- 前置：RFC-0069（多级链构建 + PEM）

## 1. `std/x509.z` 新增

| API | 语义 |
|---|---|
| `x509_is_ca(der, cert)` | BasicConstraints 存在且 `cA == TRUE`；**缺失即视为非 CA**（保守） |
| `x509_path_len_constraint(der, cert)` | 返回 `pathLenConstraint`；无该字段 -1、无 BasicConstraints -2 |
| `x509_keyusage_blocks_sign(der, cert)` | 存在 KeyUsage 扩展但**无** `keyCertSign` → true（缺席 KeyUsage 不算禁止，无法判断） |
| `x509_can_sign_certs(der, cert)` | 保守判定：必须有 KeyUsage 且含 `keyCertSign` |

`x509_build_path` 现在对**每个被当作签发者的证书**（中间证书与信任锚）要求：
`cert_is_usable_ca()` = 是 CA + KeyUsage 未禁止签发 + 满足 `pathLenConstraint`
（其下方 CA 层数 ≤ pathLen）。

## 2. `std/tls13_client.z` 新增

- `tls13_system_bundle_path()`：按顺序探测
  `/etc/ssl/certs/ca-certificates.crt`、`/etc/pki/tls/certs/ca-bundle.crt`、`/etc/ssl/cert.pem`；
- `tls13_connect_system(host, port)`：读系统 bundle 作信任锚并走 `tls13_connect_trusted`；
  找不到 bundle 返回 `err=7`；
- 锚容量提升到 **200 张 / 512 KiB**（`PemSet` 上限 200），足以容纳真实系统 bundle。

## 3. 证据

- `./z test std/x509.z` → **11 passed**（新增 1 条，用 openssl 现场生成的证书）：
  - 正常 CA（CA:TRUE + keyCertSign）→ `is_ca`、`can_sign_certs` 均为真、`pathLen == -1`；
  - **无 BasicConstraints 的证书 → `is_ca == false`**；
  - **CA:TRUE 但 keyUsage 只有 digitalSignature → `keyusage_blocks_sign == true`、`can_sign_certs == false`**；
  - 用非 CA 证书当锚 → 链构建 `NO_ANCHOR`；正常链仍 `OK`（回归）。
- `tests/tls13` → **14/14**（新增两条）：
  - PEM bundle（root+intermediate 拼接）→ `count=2 first_ok=1`；
  - **真实系统 CA bundle** → `count=148 first_ok=1`（148 张全部解码，首张可完整解析）；
    系统无 bundle 时该断言显示 skipped 而不是伪造通过。

## 4. 限制（M4，如实）

- `pathLenConstraint` 只做「下方 CA 层数」的简单约束，未实现 RFC 5280 的全部路径处理
  （name constraints、policy mapping、policy constraints 等）；
- **不做 EKU / 叶证书密钥用途检查**（`serverAuth` 未校验），也不检查叶证书的
  `basicConstraints`（若误标 CA 不会因此失败）；
- **无吊销检查**（CRL/OCSP），也无 CT（Certificate Transparency）；
- 签名算法仅 `ecdsa-with-SHA256`：**真实系统 bundle 里绝大多数根是 RSA**，
  因此对公网站点，只有使用 ECDSA 证书的服务器才可能验证通过（RSA 根/叶未实现）；
- 仍无 TLS 服务端、会话票据/0-RTT、KeyUpdate 消息收发。

# RFC-0069: 多级链构建 + PEM 解析（信任锚可为 PEM bundle）

- 状态：**已实现（M3-54，2026-11-09）**
- 关联规范：§18.2（传输安全/证书链）
- 前置：RFC-0068（单级信任锚验证）、RFC-0067（P-256 验签）

## 1. `std/x509.z` 新增

| API | 语义 |
|---|---|
| `x509_issued_by(leaf, issuer)` | **仅**判断「issuer 是否签发 leaf」（issuer 名称 DER 精确匹配 + ECDSA-SHA256 + P-256 验签），不含有效期 |
| `x509_build_path(leaf, extras[], anchors[], now) -> i32` | 链构建：反复「命中任一锚（含锚有效期）→ 否则在中间证书里找签发者」，最多 6 层；返回 `X509_PATH_OK / NO_ANCHOR / UNSUPPORTED / TOO_LONG` |
| `x509_pem_decode_all(pem, len, out, cap) -> PemSet` | 解析 PEM 中**所有** `BEGIN/END CERTIFICATE` 块并 base64 解码为 DER（最多 8 张），返回每张的偏移/长度 |

`PemSet.count` 为证书数，`PemSet.off[i]/len[i]` 指向调用方缓冲。

## 2. `std/tls13_client.z` 变化

- 服务器 **Certificate 消息中的全部证书**都会被稳定拷贝（叶证书 + 最多 6 张中间证书，
  `nth_cert_range` 逐条解析并跳过 entry extensions）；
- 信任锚输入支持 **DER 单证书或 PEM bundle**（`is_pem()` 探测），PEM 走
  `x509_pem_decode_all` → 最多 8 个锚；
- 链验证改用 `x509_build_path`，结果仍写入 `Conn.cert_chain`（1 = 通过）。

## 3. 证据

- `./z test std/x509.z` → **10 passed**（新增 2 条）：
  - 多级链（openssl 现场生成 root → intermediate → leaf）：
    1. leaf + intermediate + root → `X509_PATH_OK`；
    2. **去掉 intermediate 只给 root → `NO_ANCHOR`**（证明确实使用了服务器提供的中间证书）；
    3. 直接钉住 intermediate → `OK`；
    4. **篡改 intermediate 签名 1 bit → `NO_ANCHOR`**（链真断）。
  - PEM 解码：`BEGIN/END` 包裹的 `AAAA` → 3 字节 `00 00 00`，`count == 1`。
- `tests/tls13` → **12/12**（新增两条真实互操作）：
  - `openssl s_server -cert lt.pem -cert_chain im.pem`，客户端**只钉根证书 `rt.pem`（PEM）** →
    `cert_chain=1` + `HTTP/1.0 200 ok`（说明 PEM 解析 + 多级链 + 验签全部生效）；
  - 钉住叶证书当锚 → **拒绝**（exit 1、`fail=5`）。

## 4. 限制（M4）

- 仍**不内置公共 CA 根证书集合**：需要调用方传入 PEM bundle（例如宿主系统的
  `/etc/ssl/certs/ca-certificates.crt`），因此"零配置公网 HTTPS"仍不成立；
- 不检查 `BasicConstraints` / `pathLenConstraint` / `KeyUsage.keyCertSign` / `EKU`
  （中间证书是否为 CA 未验证——**只靠签名链，不做策略约束**，这一点很重要：通过链验证
  不等于符合 RFC 5280 路径校验）；
- 不检查叶证书密钥用途、不做 CRL/OCSP 吊销检查、链长上限 6；
- 签名算法仅 `ecdsa-with-SHA256`；RSA/secp384r1 未实现。

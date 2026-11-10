# RFC-0077: CRL 解析与离线吊销检查

- 状态：**已实现（M3-62，2026-11-09）**，客户端接线已纳入 CI（见 §3）
- 关联规范：§18.2
- 前置：RFC-0062/0066（X.509 解析与字节范围）、RFC-0074（EKU）

## 1. `std/crl.z`（新模块）

| API | 语义 |
|---|---|
| `crl_parse(der, len) -> !CrlInfo` | 解析 DER `CertificateList`：version（**裸 INTEGER**，非 `[0]`）、signature、issuer、thisUpdate、nextUpdate（可选）、revokedCertificates（最多 32 条）；每条记录保留 serialNumber 与 revocationDate 范围 |
| `crl_is_revoked(crl, crl_len, serial, serial_len)` | 序列号（大端字节，忽略前导 0）是否出现在 CRL |
| `crl_covers(crl, crl_len, now_secs)` | `nextUpdate` 未过期（无 nextUpdate 视为适用） |

**不做**（M4）：CRL 签名验证（应由调用方配合 `x509.x509_verify_sig_with` 用 CRL 签发者公钥完成）、
delta CRL、IDP/范围限制、CRL 分发点（CDP）自动下载、OCSP。

排障记录：首版把 `version` 当作 `[0] EXPLICIT` 跳过，导致整条字段链错位（`this_tag` 变成 0x30、
吊销条目数 0）；TBSCertList 的 version 是**裸 INTEGER**，修正后解析出 1 条吊销记录且序列号与
openssl 输出一致。

## 2. `std/tls13_client.z` 变化

- `x509.x509_serial_range`（新增）取叶证书序列号；
- 新增入口 `tls13_connect_trusted_crl(host, port, trust, trust_len, crl, crl_len)`：
  严格模式全部检查 + **叶证书序列号不得在 CRL 中**（命中则拒绝，`err=5`）；
- `Conn.cert_revoked`（1 未吊销 / 0 已吊销 / -1 未提供 CRL）+ `client_cert_not_revoked()`。

## 3. 证据

- `./z test std/crl.z` → **1 passed**（真实 openssl CRL）：解析出 `count=1`、
  `this_tag=UTCTime`、吊销序列号与 `openssl x509 -serial` 完全一致；被吊销序列号 → true，
  未吊销序列号 → false；`crl_covers` 在 nextUpdate 之前为 true；畸形输入报错而非"未吊销"。
- `./z test std` → **50 passed**（crl 为第 50 个模块）。
- `tests/tls13` → **22/22**，新增两条真实互操作用例（已纳入 CI）：
  - 叶证书已被 CRL 吊销 → 严格模式**拒绝**（exit 1、`fail=5`）；
  - 叶证书未吊销 → `cert_revoked=1` + `cert_chain=1` + `HTTP/1.0 200 ok`。

  期间遇到并修掉的 harness 问题（记录以免重犯）：`openssl ca` 的 `private_key` / `certificate`
  配置项是**相对当前工作目录**解析的，而不是相对 `dir=`；只用 `dir=$TMP` + 相对文件名时，
  `-revoke` / `-gencrl` 会在脚本里静默失败（不产出 CRL），改为配置中写**绝对路径**后正常。

## 4. 限制

- 客户端只在**调用方提供 CRL** 时检查（离线模型，与 `std.pkg` 的离线漏洞库一致）；
- 未验证 CRL 签名、未处理 delta CRL / 分发点 / OCSP；
- 证书链与目标站点仍不能保证"未吊销"（无 CRL 时该项为 -1，明确报告未知）。

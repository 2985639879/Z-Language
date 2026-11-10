# RFC-0080: NameConstraints 覆盖**全部** dNSName SAN（多 SAN）

- 状态：**已实现（M3-66，2026-11-09）**
- 关联规范：§18.2
- 前置：RFC-0078（NameConstraints 单个 SAN）

## 1. 修复的问题

RFC-0078 只检查叶证书的**第一个** dNSName SAN。若叶证书有多个 SAN 而约束 CA 只允许部分域名
（如 `permitted;DNS:.example.test`），一个「一真一假」的证书会被错误放行（第二个 SAN 是
`evil.test` 也会被接受）。RFC-0078 已把这一点列为已知限制，本轮把它补上。

## 2. 实现

`std/x509.z` 新增：

- `x509_all_sans_allowed(ca_der, ca_cert, leaf_der, leaf_cert) -> i32`：
  遍历叶证书 SAN 中**每一个** `[2] dNSName`（把名字拷到本地缓冲），逐个调用
  `check_one_name_constraints`（解析 CA 的 NameConstraints，permitted/excluded 都查）；
  任一失败即返回 0；无约束 / 无 SAN → 1。
- 链验证改用 `issuer_accepts_all`（`x509_verify_issued_by` 与 `x509_build_path` 都走它）。

## 3. 证据

- `./z test std/x509.z` → **15 passed**（新增 1 条）：
  CA 约束为 `permitted;DNS:.example.test`，叶证书 SAN = `in.example.test, other.evil.test`
  （第一个合法、第二个越界）→ 返回 **0**（整体拒绝）。
- 既有 NameConstraints 单测（单 SAN 合法/越界）继续通过；链验证全量回归绿。
- `tests/tls13` → **24/24**（此前 P-384 用例仍通过）。

## 4. 限制（M4）

- 仍只处理 dNSName 形式；IP/email/URI/DirectoryName 不解析、不因此拒绝；
- 无 min/max、无策略处理；无内置公共 CA 根集合；无 CRL 签名验证/OCSP/CT；无 TLS 服务端。

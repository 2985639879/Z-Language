# RFC-0078: NameConstraints（permitted/excluded dNSName）

- 状态：**已实现（M3-64，2026-11-09）**
- 关联规范：§18.2
- 前置：RFC-0069（多级链）、RFC-0070（路径约束）、RFC-0074（EKU）

## 1. 实现

`std/x509.z` 新增：

| API | 语义 |
|---|---|
| `x509_name_constraints_ok(ca_der, ca_cert, leaf_der, leaf_cert) -> i32` | 1 通过（含无约束）、0 违反 |
| `issuer_accepts(issuer_der, len, subject_der, len)`（内部） | 链构建用的封装 |

解析 `NameConstraints`（OID 2.5.29.30）：`permittedSubtrees [0]` / `excludedSubtrees [1]`
（**IMPLICIT** 标记，内容直接是 GeneralSubtree 序列，没有额外 SEQUENCE 包装），
取其中 `[2] dNSName`（`0x82`）并用**标签边界**后缀匹配：
约束 `.example.test` 命中 `in.example.test`、不命中 `notexample.test`；excluded 命中即拒绝。

链验证接入：
- `x509_verify_issued_by`：签发者 NameConstraints 不允许叶证书 dNSName → `NAME_MISMATCH`；
- `x509_build_path`：搜索中间证书时同样要求 `issuer_accepts`。

## 2. 证据

- `./z test std/x509.z` → **13 passed**（新增 1 条，openssl 现场生成的
  `nameConstraints=critical,permitted;DNS:.example.test` CA）：
  `in.example.test` → 通过；`out.evil.test` → **违反**。
- `tests/tls13` → **23/23**，新增真实互操作：CA 只允许 `.example.test`、叶证书 SAN=`localhost`
  （主机名与叶子都合法，唯独违反名称约束）→ 严格模式**拒绝**（exit 1、`fail=5`，
  `dbg_chain=0` 说明是**链验证**挡住而非主机名）。

排障记录：初版按 `[0]` 里再套一层 SEQUENCE 解析（那是显式标记的样子），IMPLICIT 标记下并没有
这层，导致约束列表被误读、合法叶证书也被判违规；随后又修掉「约束带前导 `.` 时未剥离」的
比较错误。两处都由「合法证书被拒」这一症状定位。

## 3. 限制（M4，如实）

- 只处理 **dNSName** 形式的名称约束；IP/email/URI/DirectoryName 形式的约束**不解析**
  （即不会因它们而拒绝，也不会据它们放行——保守但不完整）；
- 未实现 `min`/`max` 等 GeneralSubtree 字段、未做策略（policy）处理；
- 只检查叶证书的**第一个 dNSName SAN**（多 SAN 场景应全查，属 M4）；
- 仍无内置公共 CA 根集合、无 CRL 签名验证/delta/OCSP/CT、无 TLS 服务端。

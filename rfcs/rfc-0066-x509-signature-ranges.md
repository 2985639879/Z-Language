# RFC-0066: X.509 签名/TBS/SPKI 字节范围（验签前置）

- 状态：**已实现（M3-51，2026-11-09）**；**签名验证的密码学运算仍未实现（M4）**
- 关联规范：§18.2（证书校验）
- 前置：RFC-0062（X.509 结构解析）、RFC-0064（主机名/有效期）

## 1. 交付内容（`std/x509.z`）

| API | 语义 |
|---|---|
| `x509_tbs_range(der, cert) -> ByteRange` | `tbsCertificate` 的**完整编码**（含 SEQUENCE 头）——即证书签名覆盖的字节 |
| `x509_signature_range(der, cert) -> ByteRange` | 外层 `signatureValue` 的 BIT STRING **内容**（跳过 unused-bits 字节） |
| `x509_sig_alg_range(der, cert) -> ByteRange` | 签名算法 OID 的内容字节（例：ecdsa-with-SHA256 = `2A 86 48 CE 3D 04 03 02`） |
| `x509_spki_bits_range(der, cert) -> ByteRange` | SubjectPublicKeyInfo 公钥 BIT STRING 内容（EC 未压缩点 = 65 字节 `04‖X‖Y`） |

`ByteRange{ off, len, ok }` 全部指向**原 DER 缓冲**（零拷贝），调用方可直接据此做哈希/验签。

## 2. 证据

`./z test std/x509.z` → **7 passed**（新增 1 条，使用 openssl 生成的 ECDSA P-256 证书）：

- `tbs.off == 4`（证书 SEQUENCE 头之后）且 `der[tbs.off] == 0x30`；
- 签名值长度落在 68..74 字节且以 `0x30` 开头（ECDSA 签名为 `SEQUENCE{INTEGER r, INTEGER s}`）；
- 签名算法 OID 长度 8，首字节 `0x2A`、末字节 `0x02`（= ecdsa-with-SHA256）；
- 公钥 BIT STRING 内容 65 字节且首字节 `0x04`（未压缩 EC 点）；
- `tbs` 完全落在证书内，签名范围位于 `tbs` 之后。

## 3. 仍未实现（M4，诚实说明）

- **签名验证的密码学运算尚未实现**：没有 P-256 ECDSA 验签、也没有 RSA（PKCS#1 v1.5 / PSS）验签，
  因此 TLS 客户端**仍不能判断证书是否由可信 CA 签发**（RFC-0064 的限制照旧：主机名+有效期
  ≠ 可信，不可用于生产）。
- M3-51 期间尝试实现 P-256 验签（`std/p256.z`：32-bit limb 大整数 + 二进制长除法约简 +
  Jacobian 点运算 + FIPS 186-4 验签流程），但**未完成即放弃**：Z 当前不支持 `u128`、类型别名、
  匿名结构体字面量（`.{ ... }`），把 256 位域算术与点运算逐层写对需要更多轮次与更细的单测；
  为避免提交半成品（错误实现比没有实现更危险），该文件已删除，仅保留本 RFC 的字节范围
  前置能力。后续建议：先在 Zig 侧（编译器仓库内）实现并用 Python 交叉验证，再移植到 std。
- 也缺：证书链构建/信任锚、CRL/OCSP、RSA 密钥类型支持。

## 4. 门禁

- `zig build test` rc=0；run.sh **49/49 + 71/71**；`./z test std` 47；tests/tls13 **8/8**；
  fmt / docs / lint / coverage / code_size 全绿。

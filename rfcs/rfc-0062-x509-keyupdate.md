# RFC-0062: X.509 证书 DER 解析（RFC 5280 子集）+ TLS 1.3 KeyUpdate

- 状态：**已实现（M3-45，2026-11-08）；证书链密码学校验/TLS 握手驱动仍为 M4**
- 关联规范：§18.2（传输安全/证书）、§10.2（HTTPS 客户端）
- 前置：RFC-0057..0061（TLS 地基五件套）

## 1. 交付内容

### 1.1 新模块 `std/x509.z`（DER 解析，RFC 5280 子集）

| API | 说明 |
|---|---|
| `x509_read_tlv(buf, off, limit)` | DER TLV 读取（短/长格式长度，≤4 字节长度字节，拒绝不定长） |
| `x509_parse(der, len)` | 解析 Certificate：`SEQUENCE { tbsCertificate, sigAlg, sigValue }`；tbs 中依次跳过 `[0] version`、serial、sigAlg、issuer，取 validity/subject/SPKI，再取 `[3] extensions` |
| `x509_time_to_unix(buf, off, len, tag)` | UTCTime `YYMMDDHHMMSSZ` / GeneralizedTime `YYYYMMDDHHMMSSZ` → Unix 秒（Howard Hinnant `days_from_civil`） |
| `x509_not_before/not_after/total_len/san_count/spki_bits/is_ec/is_rsa` | 结果访问器 |
| `x509_cn(der, cert)` / `x509_first_dns_san(der, cert)` | subject CN（OID 2.5.4.3）与第一个 SAN dNSName（OID 2.5.29.17 → `[2] dNSName`）的 `str` 视图 |

### 1.2 `std/tls13.z` 追加 KeyUpdate（RFC 8446 §7.2）

- `tls13_update_traffic_secret(secret, out_secret) -> Tls13TrafficKeys`：
  `application_traffic_secret_N+1 = HKDF-Expand-Label(secret_N, "traffic upd", "", 32)`，
  并派生新一代 key/iv/finished_key（派生失败返回全零三件套，可通过 key 全零判定）。

## 2. 证据

- `./z test std/x509.z` → **3 passed**（用 openssl 生成的 **ECDSA P-256 自签证书**，
  测试文件内嵌 426 字节 DER 并注明可复现的生成命令）：
  - `total_len = 426`；
  - `notBefore = 1794232955`、`notAfter = 1825768955`（与 `openssl x509 -dates` 完全一致：
    2026-11-09T14:02:35Z / 2027-11-09T14:02:35Z）；
  - `CN = "example.test"`（subject 中 OID 2.5.4.3 后的 UTF8String）；
  - SAN `dNSName` 计数 **2**、第一个为 `"example.test"`；
  - SPKI：识别为 **EC**（非 RSA）、公钥 520 bit（未压缩点 65 字节）；
  - 畸形 DER（截断）被拒绝；UTCTime 单测独立验证 `261109140235Z → 1794232955`。
- `./z test std/tls13.z` → **7 passed**（新增 KeyUpdate：新一代 secret 与旧的不同，
  且与直接用新 secret 派生的 key 完全一致）。
- e2e `tests/cases/x509_parse.z`：输出 `total/not_before/not_after/cn/san_count/san/
  spki_bits/kind=ec`，与 `.expected` 逐字节一致 → run.sh **47/47 正向**；`./z test std` **46**。

## 3. 限制（M4，明确不做的事）

- **不做密码学验证**：不验证签名、不构建/校验证书链（无信任锚）、不校验证书有效期是否
  覆盖当前时间、不校验 SAN 与目标主机名是否匹配 → 因此该解析器**不能用于安全决策**，
  仅用于结构解析与后续握手的元数据提取。
- 不解析 EKU/KeyUsage/BasicConstraints/CRL/OCSP；不支持 BER 不定长、>64KiB 证书、PEM 封装。
- KeyUpdate 只提供 secret 前进函数；TLS 握手中的 KeyUpdate 消息收发随握手驱动一起（M4）。

## 4. 门禁

- `zig build test` rc=0；run.sh **47/47 + 71/71**；`./z test std` 46；fmt **247 文件**。

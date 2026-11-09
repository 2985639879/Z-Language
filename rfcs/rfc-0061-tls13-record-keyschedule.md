# RFC-0061: TLS 1.3 记录层与密钥调度（§18.2）

- 状态：**已实现（M3-44，2026-11-08）；握手驱动/证书链/ALPN 仍为 M4**
- 关联规范：§18.2（传输安全）、§10.2（HTTP TLS）
- 前置：RFC-0057（HKDF）、RFC-0058（ChaCha20-Poly1305）、RFC-0059（AES-128-GCM）、
  RFC-0060（X25519）

## 1. 交付内容（新模块 `std/tls13.z`）

| API | 说明 |
|---|---|
| `tls13_key_schedule(ecdh, th_hs, th_ap)` | 完整 1-RTT 密钥调度（RFC 8446 §7.1）：early / derived / handshake / master secret、四个方向 traffic secret，以及每个方向的 `key`(16) / `iv`(12) / `finished_key`(32) |
| `tls13_derive_secret` / `tls13_derive_secret_empty` | `Derive-Secret(secret, label, TH)` |
| `tls13_record_encode_plain` | TLSPlaintext：`type ‖ 0x0303 ‖ length ‖ fragment` |
| `tls13_record_encode_aead` | TLSCiphertext：外层 `23 ‖ 0x0303 ‖ len`，inner plaintext = `data ‖ content_type`，nonce = `iv XOR seq`，AAD = 5 字节记录头，支持 AES-128-GCM 与 ChaCha20-Poly1305 |
| `tls13_record_open` | 解密 + 去 padding + 返回内层 content_type；认证失败/序号不匹配 → 0 |
| `Tls13Transcript`（`_init/_add/_hash/_len`） | 握手消息累积（含 4 字节头）+ SHA-256 transcript hash |
| `tls13_finished_verify_data` | `HMAC(finished_key, transcript_hash)`（§4.4.4） |

## 2. 证据

- `./z test std/tls13.z` → **6 passed**：
  1. **密钥调度全链**：以 `ecdh = 0x10..0x2f`、`TH_hs = SHA256("client-hello"‖"server-hello")`、
     `TH_ap = SHA256(...‖"server-finished")` 计算，逐字段比对 **独立 Python 实现**（按 RFC 8446 §7.1
     公式用 `hmac`/`hashlib` 直接编码）得到的 early / derived_early / handshake_secret /
     c_hs / s_hs / master / c_ap / s_ap 以及 `key`/`iv`/`finished_key`，全部逐字节一致；
  2. 明文记录编码（type/版本/长度/首字节）；
  3. AES-128-GCM 记录往返（加密 → 解密 → 内层 type=23、明文还原）；
  4. ChaCha20-Poly1305 记录往返（seq=5、内层 type=22）；
  5. **seq 不匹配**与**密文篡改**都必须认证失败；
  6. transcript 累积 + finished verify_data（对比 Python 的 `HMAC(finished_key, TH)`）。
- e2e `tests/cases/tls13_keyschedule.z`：输出 handshake/master/c_ap secret、`c_hs_key`/`c_hs_iv`、
  明文记录长度 9、AEAD 记录长度 26、解密长度 4、明文 `ping`、内层 type 23 —— 与 `.expected`
  逐字节一致 → run.sh **46/46 正向**；`./z test std` **45**。
- 说明（诚实）：密钥调度向量来自**独立的 Python 参考实现**（RFC 8446 §7.1 公式逐条编码），
  不是 RFC 8448 的原文数值（当前环境无法联网取 RFC 8448 附录）。因此这是一个
  「双实现一致性」验证，而非 RFC 官方向量比对。

## 3. 实现中记录的 Z 语言缺陷/约束（均为真实踩坑）

1. **`len` 不能用作变量/参数名**：checker 把裸标识符 `len` 解析成 `@len` 内建，导致
   `if (cap < len + 5)` 报出 `operator requires numeric operands, found 'void' and '*mut u8'`。
   → 全部改名为 `dlen`。（建议后续在 checker 侧把 `len` 从裸标识符解析中排除。）
2. **「早返回 `if` + 直接把参数值存入裸指针」会误报 E0202**，且诊断 span 落在**前面那行 `if`**
   上（看起来完全不相关）。最小复现：

   ```z
   pub fn f(content_type: u8, out: *mut u8, cap: usize) -> usize {
       if (cap < 100) { return 0; }   // ← 报错定位在此行
       *(out + 0) = content_type;     // ← 实际触发点
       return 7;
   }
   ```
   把参数先复制成同类型局部变量（`let ct: u8 = content_type;`）再写指针即可绕过；
   `docs/m1-language.md` 已记录该限制与绕过方式。
3. 结构体多个字段不能同时 `&mut` 借用（E0303）：密钥调度改为先用局部变量算完再一次性组装
   结构体；测试里把 `key`/`iv` 先拷贝到局部再传入。
4. 结构体字段不能用命名常量作数组长度（需字面量），因此 transcript 缓冲改为运行期
   `@alloc(32KiB)` 一次性分配。
5. `_ = expr;` 不是合法丢弃语句；需绑定到具名变量或使用结果。

## 4. 限制 / 后续（M4）

- **仍未实现**：ClientHello/ServerHello/EncryptedExtensions/Certificate/CertificateVerify/
  Finished 的**握手驱动**（消息构造与解析）、X.509 证书链校验、SNI/ALPN、密钥更新
  （KeyUpdate）、会话票据/0-RTT、后量子混合组（X25519MLKEM768）。
- 因此 **§18.2 TLS 端到端仍未达成**：现有五块地基 = 密钥调度 + ChaCha20-Poly1305 +
  AES-128-GCM + X25519 + 记录层/transcript；握手层是下一步。

## 5. 门禁

- `zig build test` rc=0；run.sh **46/46 + 71/71**；`./z test std` 45；fmt 与 lint 门禁见提交信息。

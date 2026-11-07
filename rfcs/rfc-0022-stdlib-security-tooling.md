# RFC-0022: 标准库补齐（crypto/cli/容器）+ 工具链（bench/doc/fix/-g）+ HTTP 语义层

- 状态：**已实现（M3-1，2026-11-07）**
- 关联规范：§14.1（标准库范围）、§15.2.1–15.2.6（HTTP 语义）、§16（CLI/退出码/配置优先级）、
  §17.1–17.2（工具清单/DWARF v5）、§18.2（密码学使用）、§8.4.3(5)（CheckedSlice）
- 前置：RFC-0008/0016/0017（包管理与网络）、RFC-0013（测试框架）

## 1. 标准库新增

| 模块 | 新增 | 说明 |
|---|---|---|
| `std.crypto` | `crypto_sha256[_hex]`、`crypto_hmac_sha256[_hex]`、`crypto_hex_encode/decode`、`crypto_constant_time_eq`、`crypto_secure_random` | FIPS 180-4 SHA-256（纯 Z，NIST 向量）、RFC 2104 HMAC（RFC 4231 向量）；CSPRNG 调 runtime `zrt_random_bytes`（getrandom(2)/`/dev/urandom`） |
| `std.cli` | `CliSpec`/`CliArgs`、`cli_parse`、`cli_help`、退出码 0..4、`cli_resolve_value`、`cli_env_name` | 定长无分配；长/短/`=`/`--`/位置/缺值/未知；配置优先级 CLI>env>项目>用户>默认（§16.4） |
| `std.mem` | `FixedBuffer`（bump，零堆分配）、`CheckedSlice`（越界返回 `error.out_of_bounds`） | CheckedSlice 每次访问仍检查（§8.4.3(5) 的"一次校验后免检"优化 M4） |
| `std.collections` | `DequeI64`（环形缓冲，倍增扩容）、`PriorityQueueI64`（二叉最小堆） | 仅 i64 具体版本；泛型版 M4 |
| `std.http_ext` | `err_response` + 常用 helper、`page_offset/page_cursor`、`idempotency_key/get/put/clear`、`healthz/readyz`、`cors_apply[_credentials]/cors_preflight` | §15.2.1 统一错误 JSON、§15.2.2 分页（limit≤100）、§15.2.3 幂等键（进程内 8 条）、§15.2.6 健康检查、§15.2.5 CORS |

## 2. 工具链

- `z bench [--filter/--iters] [path]`：bench 模式测试运行器（= `z test --bench`）。
- `z doc [--out DIR] [PATH...]`：扫描 `//!`/`///` 生成 Markdown API（模块页 + index；无文档标 `_(no docs)_`）。
- `z fix --edition <e> [--dry-run|--check] [PATH]`：最小安全迁移（`z.pkg` edition 字段 + `//` 行尾空白），
  幂等、`--check` 有迁移项 exit 1、未知 edition exit 2；从 PATH 向上找最近 `z.pkg`。
- `z build -g/--debug-info`：release 模式（ReleaseSafe）下也输出 **DWARF v5**（`-g -gdwarf-5`）；
  Debug 构建同样显式 v5。验证：`readelf --debug-dump=info` 版本 5。

## 3. 门禁与证据

- runtime `test_zrt_rand.c` **97/0**（host+musl）：长度/非全零/两次不同/非法参数。
- `./z test std` **29 passed**；`tests/stdlib_extra/run.sh` **41/41**（SHA-256/HMAC/CLI/FixedBuffer/
  CheckedSlice/Deque/PQ 断言，3 次稳定）。
- `tests/http_ext/run.sh` **3/3**（42 条客户端断言：错误 JSON/分页/幂等重放/health/ready/CORS）。
- `tests/tools/run.sh` **11/11**：`z bench`、`z doc`、`z fix --check/--dry-run/apply/幂等/未知 edition`、
  `z build -g` DWARF v5、help 文本。
- 单测总计 **1296**（新增 doc 4 + fix 4）；fmt **145 文件**；code_size 经评审重新基线（std API 增长）。
- CI：新增 runtime rand 自测、`tests/http_ext`、`tests/tools` 步骤。

## 4. 限制

- crypto 无 SHA-1/MD5/AES/签名（ed25519 在 pkg.zig Zig 侧）；SHA-256 未做指令级优化。
- `std.cli` 无嵌套子命令树/本地化；args 为空格分隔单字符串（非 argv 切片）。
- Deque/PQ 仅 i64；CheckedSlice 未做一次校验后免检；FixedBuffer 无 free/realloc。
- HTTP 语义层：无 TLS、无分布式/持久化幂等、无 radix 路由（M2 Router 8 路由）、`details` 需合法 JSON。
- `z doc` 行级扫描不解析类型；`z fix` 迁移集最小（不改语法）；DWARF v5 仅用户/运行时对象
  （Zig 自带 musl 启动对象仍为 v4）。

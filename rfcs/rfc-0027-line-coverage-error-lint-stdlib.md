# RFC-0027: 行级覆盖率 + §6.6 错误处理 Lint + 标准库 SHA-1/Base64/URL/RFC3339

- 状态：**已实现（M3-6，2026-11-08）**
- 关联规范：§19.1（行覆盖）、§6.6/§19.2.5（错误收敛与错误处理门禁）、
  §14.1（crypto/encoding/time）、§18.2（SHA-1 标准实现）
- 前置：RFC-0025（函数级覆盖率/分配门禁）、RFC-0026（CI 门禁）

## 1. 行级覆盖率（§19.1，codegen/pipeline/coverage.zig）

- 覆盖率模式（`--coverage`）在函数级计数之外，为**每条可执行语句**按 (file,line) 去重插桩：
  `static uint32_t z_cov_lines[N]` + `{file,line}` 表，语句前 `z_cov_lines[i]++`；
  声明/空行/纯注释不插桩；同一行多次执行累加。
- 数据格式扩展（向后兼容）：函数记录保持 `c_name<TAB>count<TAB>file<TAB>line`；
  新增行记录 `@L<TAB>file<TAB>line<TAB>count`（先函数后行，按 file,line 稳定排序）。
- `coverage.zig` 识别 `@L`：行计数聚合到文件级 `DA:<line>,<count>`（同 file,line 求和）；
  无 `@L` 数据时退回函数级行近似（兼容旧数据）。
- 证据：codegen 38 单测；`tests/coverage/run.sh` **10/10**（@L 格式、覆盖行 count≥1、
  未执行行 count=0、DA 输出、report/summary、默认构建无插桩、z test --coverage 合并）。
- 限制：行级（无分支/区域覆盖）；行去重粒度为源码行；atexit 不覆盖 panic/abort。

## 2. §6.6 错误处理 Lint（lint_rules.zig）

- **L0004 error-forwarding**：函数返回含 `!`、函数体 `try` ≥1、语句数 ≤3、无 catch/match/
  `error.` 构造、且非边界函数 → warning（薄转发函数；提示处理错误或改为非失败 API）。
  边界函数（main/`*_handler`/`handle_*`）交给 L0005，避免重复。
- **L0005 boundary-try-without-handling**：边界函数内 `try` ≥3 且无 catch/match → warning
  （§6.6.4 边界层错误转换缺失）。
- 实现：无分配 token scanner（跳过注释/字符串/字符字面量；支持多行函数头），诊断指向函数名；
  `RULES = L0004,L0005,L0007,L0008,L0009`。
- **去重修复**：`pipeline.lint` 之前在 raw input 与 module 两处调用行级规则导致重复诊断；
  M3-6 只在 raw input 扫描一次（WIP 文件仍可 lint），lint gate 基线 15 → **12 warning / 0 error**。
- 测试：lint_rules **13**（L0004 4 正/6 负、L0005 4 正/5 负、行列断言）+ 原 8 条安全规则。
- 限制：token 级非 AST（语句数=分号计数、fallible 头检测、边界命名固定），可能误报。

## 3. 标准库（§14.1）

- `std.crypto`：`crypto_sha1(_hex)`（RFC 3174，`abc`/空串向量）、`crypto_hmac_sha1(_hex)`
  （RFC 2104，块 64）、`crypto_base64_encode/decode`（RFC 4648 padding/非法字符错误）。
- `std.encoding`：`url_encode`（RFC 3986 unreserved，%XX 大写）、`url_decode`（拒非法 %/截断）、
  `query_param_parse`（`a=1&b=2`，% 解码）。
- `std.time`：`time_parse_rfc3339`（UTC/`±HH:MM` 偏移 → epoch 秒）、`time_format_rfc3339`
  （UTC `Z`）；无时区数据库。
- 证据：stdlib_extra **61/61**（SHA-1 `a9993e36…`、HMAC-SHA1、base64 `aGk=`、URL encode/roundtrip、
  RFC3339 format/offset parse，3 次稳定）。
- 限制：无 AES/Ed25519（Z 侧）、无完整时区库、URL 仅 UTF-8 字节编码、Base64 不支持 URL-safe variant。

## 4. 门禁

- `zig build test` rc=0；`tests/run.sh` 29/29+52/52；coverage 10/10、stdlib_extra 61/61、
  lint_gate 41 文件 0 error/12 warning、算法注册表 24/24、code_size PASS、fmt canonical、
  docs_check PASS。

## 5. 限制

- 覆盖率无分支/条件覆盖、无并发合并协议；错误处理 Lint 非 AST 级；
  SHA-1 仅用于兼容场景（安全新设计仍用 SHA-256/HMAC-SHA256）；RFC3339 仅 UTC/偏移换算。

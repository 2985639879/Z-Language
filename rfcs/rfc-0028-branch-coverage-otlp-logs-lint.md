# RFC-0028: 分支覆盖率 + OTLP 日志导出/日志文件 sink + L0006 错误集变体 Lint

- 状态：**已实现（M3-7，2026-11-08）**
- 关联规范：§19.1（分支覆盖）、§10.7.2/§10.7.5（OTLP 日志导出、日志文件 sink）、
  §6/§19.2.5（错误集变体使用）
- 前置：RFC-0025（覆盖率/分配门禁）、RFC-0027（行覆盖率/错误 Lint）

## 1. 分支/条件覆盖率（codegen + coverage.zig）

- 覆盖率模式下对每个 `if`/`while`/`for` 条件插桩：条件**只求值一次**（临时 bool），
  `z_cov_br_true[N]`/`z_cov_br_total[N]` + `{file,line}` 表；if 的 else 由 total-true 推导；
  for-in 每迭代 total/true 同增；同日多条件共享同一对计数器（行粒度）。
- 数据格式（4 列，兼容 parser）：`@B<TAB>file<TAB>line<TAB>true_count`、
  `@N<TAB>file<TAB>line<TAB>total_count`（先函数→@L→@B/@N，按 file,line 稳定排序）。
- `coverage.zig` 解析 @B/@N → lcov `BRDA:<line>,0,0,<true>` / `BRDA:<line>,0,1,<false>`
  （未执行 `-`）+ `BRF/BRH`；文件无分支数据时输出 `BRF:0/BRH:0`。
- 证据：codegen 38 单测；coverage **8** 单测（含 @B/@N→BRDA 测试）；`tests/coverage`
  **13/13**（if true/false、while true2/total3、for-in 3/3、副作用只求值一次、DA/BRDA）。
- 限制：行粒度非 per-branch id（同 line 多条件合并）；无 MC/DC；atexit 不覆盖 panic/abort。

## 2. OTLP 日志导出 + 日志文件 sink（std.log/std.otlp）

- `std.log`：最近日志环形缓冲（32 条：`log_recent_count/at/clear`，ts/level/msg）；
  文件 sink `log_set_file(path)`（append 语义：读旧+重写，失败 `error.log_io`）、
  `log_close_file`、`log_file_written`、`log_file_errors`；file sink 与 stderr 并存。
- `std.otlp`：`otlp_build_logs(service, buf, cap)`（resourceLogs→resource(service.name)→
  scopeLogs(z.std.log)→logRecords：timeUnixNano/severityNumber(1/5/9/13/17)/severityText/
  body.stringValue/attributes[level]）；`otlp_export_logs(host,port,service,...) -> i32` POST
  `/v1/logs` 返回状态码；`otlp_export_logs_ok` 判 2xx。
- 证据：`./z test std` 35；`tests/otlp_logs` **10/10**（python 双 stub：200 捕获 JSON / 真实 404；
  校验结构/服务名/severity/body/time；日志文件 sink 行含 `file-sink-test`+`level=info`；3 次稳定）。
- 限制：仅 OTLP/HTTP JSON（无 protobuf/gRPC/TLS/压缩/重试/批量）；ring 32 条无轮转/采样；
  file append O(n²) 小文件场景。

## 3. L0006 未使用错误集变体（lint_rules）

- 识别 `error Set { ... }` 声明变体（payload 只记名），全文件搜索 `.name` 使用证据；
  未使用 → L0006 warning（行/列指向变体）。策略：同文件同名变体共享使用证据、单文件级、
  任意 `.name` 算使用（宁漏报不误报）、>256 变体不报。
- 证据：lint_rules **18** 单测（+5 L0006 正负例）；lint_gate **41 文件 0 error/21 warning**
  （L0006 新增 7 条：跨模块使用的 resolve/connect/timeout/too_large 等被判未用——已知单文件限制）。

## 4. 门禁

- `zig build test` rc=0；`tests/run.sh` 29/29+52/52；coverage 13/13、otlp_logs 10/10、
  observability 18/18×3、stdlib_extra 61/61；fmt **181 文件**；docs_check PASS；code_size PASS；
  lint gate 0 error/21 warning；算法注册表 24/24。

## 5. 限制

- 分支覆盖为行粒度、无 MC/DC；OTLP logs 仅 HTTP/JSON 子集；日志 file sink 无轮转；
  L0006 单文件级会误报跨模块使用的变体（已在 baseline 记录）。

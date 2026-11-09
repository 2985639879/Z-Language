# RFC-0049: histogram exemplars + 注册表私有认证（token 来源/Bearer 校验）

- 状态：**已实现（M3-32，2026-11-08）**
- 关联规范：§10.7（exemplars/可观测性）、§13.3（私有注册表认证）
- 前置：RFC-0035（labels/采样）、RFC-0026（注册表签名/yank）

## 1. histogram exemplars（std/metrics.z / std/otlp.z）

- 新增 `Exemplar{trace_id, span_id, value, ts_ns}`；每个 histogram 序列保留最近 **≤4** 条 exemplar
  环（满则覆盖最旧）；heap 存储（trace ≤32 hex 字符/span ≤16 复制副本）。
- API：`histogram_observe_exemplar(name, trace, span, ns)`、
  `histogram_observe_exemplar_labeled(...)`、`histogram_observe_exemplar_labels(...)` + 单例版
  `metrics_histogram_observe_exemplar[_labeled|_labels]`；无 exemplar 的 `histogram_observe`
  行为/文本输出与旧版一致。
- 文本导出（始终，有 exemplar 时）：
  `# exemplar dur{trace_id="...",span_id="...",value="..."} <ts_ns>`。
- OTLP：histogram dataPoints 增加 `exemplars:[{asInt,timeUnixNano,traceId,spanId}]`（≤4 条）；
  无 exemplar 不输出 `exemplars` 字段（旧 JSON 兼容）。修复 +Inf bucket 搜索与 exemplar 注释
  冲突导致的 count/sum 污染（单测断言 `"count":"1","sum":"1500"`）。
- 证据：std/metrics **12**（+4：文本 exemplar/ring ≤4 淘汰/labeled/无 exemplar 兼容）、
  std/otlp **10**（+2）、tests/otlp e2e **24/24 ×3**（+2：stub 校验 traceId/spanId/asInt 且
  plain histogram 无 exemplars）。
- 限制（M4）：每序列 ≤4；trace/span 按字节截断不校验 hex；value 仅整数（asInt，无 asDouble）；
  ts 为 wall clock；metrics 文本缓冲 8KiB 可能截断大量 exemplar；仅 histogram；无 OpenMetrics
  exemplar 查询语义。

## 2. 注册表私有认证（compiler/src/pkg.zig）

- token 来源优先级：`--token` > env `Z_PKG_TOKEN` > `z.pkg [registry] token_env = "ENV_NAME"`
  （从该 env 读取；新增 `RegistryConfig{token_env}` 解析/校验）。
- 纯 helper：`resolveRegistryTokenSources`、`validateRegistryToken`（非空、≤512B、无 CR/LF）、
  `appendAuthorizationHeader`；所有带 token 请求发 `Authorization: Bearer <token>`（发头前再校验）。
- 写操作（publish/yank/deprecate）缺 token → **exit 2** 明确错误「requires a token (--token,
  Z_PKG_TOKEN, or z.pkg [registry] token_env)」；读操作（add/update 的 GET index/package）可匿名。
- `--no-auth`：显式匿名读；写操作用 → 明确错误（仅读可用）；token 空/超长/CRLF → exit 2（防头注入）。
- 证据：pkg 单测 **33**（+4：优先级/长度+CRLF/缺 token+--no-auth/Authorization 头）、
  tests/registry **30/30**（+4：无 token exit2 提示、`Z_PKG_TOKEN` publish 3 次稳定、`--token`
  优先于错误 env、CRLF 拒绝）；真实 token_env 手工验证 publish exit0。
- 限制（M4）：仅静态 Bearer token（无 OAuth/短期凭证轮换/scope）；校验仅空/长度/CRLF；
  token_env 每命令读 manifest；TLS 仍缺。

## 3. 门禁

- `zig build test` rc=0；run.sh **37/37 + 63/63**；专项 e2e 全绿（otlp **24/24**、registry **30/30**、
  ui 12/12、http2 17/17、security 12、stdlib_extra 93、repl 4、profile 4、pkg 17、observability
  18×3、http 40×3 等）；fmt **222 文件**；docs_check PASS；coverage gate PASS；code_size PASS；
  lint gate 47 文件 0 error/23 warning。

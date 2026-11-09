# RFC-0055: 远程动态采样配置（§10.7）

- 状态：**已实现（M3-38，2026-11-08）**
- 关联规范：§10.7（可观测性远程配置/动态采样）
- 前置：RFC-0012（可观测性/采样）、RFC-0049（exemplars）

## 1. 能力

运营侧可在运行期通过宿主 HTTP 管理端点调整 trace 采样比例，无需重启：

- `trace_sampling_apply_remote(body, token) -> i32`（HTTP 状态码语义）：
  - `body`：`ratio=1/10`、`ratio=0.5`、`sampling=3/4`，或裸 `NUM/DEN`；
  - `token`：环境变量 `Z_OTEL_SAMPLING_ADMIN_TOKEN` 非空时必须相等，否则 **403**；
  - 载荷空/超 256B/无法解析 → **400**；正常应用 → **200**（并 `remote_updates++`）。
- `trace_sampling_status() -> SamplingStatus`：`sampling=NUM/DEN updates=U rejected=R`。
- `trace_sampling_remote_updates()` / `trace_sampling_remote_rejected()` 计数。
- 拒绝路径统一计入 `remote_rejected`，便于告警。

## 2. 实现要点

- 采样比例存于 `TraceRing.samp_num/samp_den`（既有确定性哈希采样，同 `trace_id` 结果稳定）；
  新增 `remote_updates`/`remote_rejected` 两个计数器字段。
- 载荷解析新增 `trace_parse_ratio_range(s, from, to)`（按子串区间解析，等价于既有
  `trace_parse_ratio_text` 语义：`NUM/DEN`、`0.x`、`N`；`num>den` 钳制为 `den`）。
- 状态文本使用局部 `[96]u8` 直接索引写出（Z 当前对「指针写内联数组字段」生成无效，
  与 `std.log.log_render_line` 同构），再整体赋给 `SamplingStatus.buf`。

## 3. 宿主集成（示例，tests/observability 已验证）

```z
if (text.eql(path, "/admin/sampling")) {
    let rc = trace_sampling_apply_remote(req.body(), req.header("x-admin-token") orelse "");
    res.status(rc);
    res.text(if rc == 200 { "applied" } else { "bad_request" });
} else if (text.eql(path, "/admin/sampling/status")) {
    var st = trace_sampling_status();
    let n = st.len;
    let body = obs_rt.zrt_str_make((&mut st.buf[0]) as *mut u8, n);
    res.text(body);
}
```

## 4. 证据

- `./z test std/trace.z` → **9 passed**（+4：`ratio=1/10`、`sampling=0.5`、空/超长载荷 400 + 拒绝计数、
  无令牌环境时不需要令牌）。
- `tests/observability`（3 次迭代）：**21 passed ×3**（原 18 + 3：apply `ratio=1/10` → 200 `applied`；
  `status` 反映 `sampling=1/10` 且 `updates=1`；空载荷 → 400 且 `rejected=1`）。

## 5. 限制（M4）

- 令牌为静态共享密钥（无 OAuth/轮换/审计留痕）；仅支持采样比例，无按服务/按 span 名/尾部采样；
- 端点由宿主应用自行挂载（库不内建 HTTP 路由与鉴权中间件）；
- 无配置持久化（重启回落 `Z_OTEL_SAMPLING_RATIO` 环境变量）；无配置下发协议（OTLP/OpenTelemetry
  remote config 未实现）。

## 6. 门禁

- `zig build test` rc=0（1688）；run.sh **40/40 + 69/69**；`./z test std` **42**；testing 17/17；
  observability **21×3**；fmt **234 文件**；docs_check PASS；coverage gate PASS；code_size PASS；
  lint gate 48 文件 0 error/24 warning。

# RFC-0035: FastCGI 多路复用 + z doc HTML + OTLP labels/动态采样

- 状态：**已实现（M3-18，2026-11-08）**
- 关联规范：§15.2（FastCGI 多路复用）、§17.1（`z doc`）、§10.7（OTLP labels/采样）
- 前置：RFC-0026（FastCGI 响应端）、RFC-0024（可观测性）、RFC-0023（文档工具）

## 1. FastCGI 单连接多路复用（std/fastcgi.z）

- `FCGI_MAX_CONCURRENT = 16`、`FCGI_MPX_MAX_PARAMS/BODY = 1MiB`；per-request `MpxSlot` 状态表。
- `fcgi_serve` 升级为交错读循环：按记录到达顺序解析 → 按 `request_id` 查找/分配槽 → BEGIN（role/
  flags/KEEP_CONN）/PARAMS（懒分配+解析）/STDIN（懒分配/追加）→ **空 STDIN 即按完成顺序调用 handler**
  （读循环不阻塞等待某请求全部输入）；handler 前设置 `conn.reqid`，STDOUT/STDERR/END_REQUEST 带正确
  request_id；完成后释放槽；无活跃请求且 KEEP_CONN=false → 关闭。
- 容量满 → 新 BEGIN 返回 `END_REQUEST(protocol=2 OVERLOADED)` 并忽略该 ID 后续记录（文档化）；
  ABORT 释放槽；未知 ID 记录忽略；旧单请求 API/行为不变。
- 证据：`./z test std/fastcgi.z` 2；`tests/fastcgi` **12/12**（新增 `interleave_ok`：BEGIN1,BEGIN2,
  PARAMS1,PARAMS2,STDIN1,STDIN2 → 两请求正确 STDOUT/END；`keep_after_mpx_ok`：同 socket 第 3 请求，
  3 次稳定；旧 10 项不回归）。
- 限制：并发 ≤16；无 ABORT 响应语义；无流式/异步（请求体整体缓冲，mpx 单请求 params/body 各 1MiB）；
  无 TLS/多进程。

## 2. `z doc --format html`（compiler/src/doc.zig）

- `z doc [--out DIR] [--format md|html] [paths...]`（支持 `--format=html`）：HTML 每模块
  `<name>.html` + `index.html`；动态文本全转义 `& < > " '`；语义标签
  `<h1>/<h2>/<pre><code>/<p>`、`(no docs)` 标记、index 相对链接、内联最小 style、无外链；
  非法/缺值 format → exit 2；默认 md 输出不变。
- 证据：doc.zig **8**（+4：转义/模块页/index 链接/非法 format+md 兼容）；tests/tools **28/28**
  （+3：HTML 生成/标签/转义/链接、3 次 byte-identical、非法 format exit2）。
- 限制：行级扫描不类型检查；不做 Markdown→HTML 转换（文档内反引号按纯文本转义）；无搜索/JSON/
  主题模板/源码链接；同名模块 `<name>-N` 去重。

## 3. OTLP metrics labels + trace 动态采样（std/metrics/trace/otlp）

- metrics：`counter_add_labeled/gauge_set_labeled/histogram_observe_labeled`（+单例版），按
  `(name,label_key,label_value)` 聚合；与普通指标共享 64 槽上限（满 → `metrics_overflow++` 丢弃）；
  文本导出 `name{label="v"}` / `name_total{label="v"}` / histogram bucket/count/sum；OTLP metrics
  dataPoints 携带 `attributes:[{key,value:{stringValue}}]`（无 label 时输出与旧版逐字节兼容）；
  新增 gauge 导出。
- trace：`trace_set_sampling_ratio(num,den)`（den=0 false，num>den 钳制；比例 [0,1]）+ 启动惰性读取
  `Z_OTEL_SAMPLING_RATIO`（`1/10` 或 `0.1`，默认 1.0）；`trace_should_sample(trace_id)` 按 trace_id
  FNV 确定性抽样（同 trace 一致）；未采样 span 不进 ring，`trace_dropped()` 计数。
- 证据：std/metrics 4、std/trace 5、std/otlp 6；tests/observability **18×3**（labeled counter/
  histogram 出现在文本输出）；tests/otlp **21×3**（labeled metrics JSON + attributes stub 校验；
  0% → `spans:[]`/dropped=1，100% → 含 `sampled-in`）。
- 限制：单 label key/value（无 label set/多 label/exemplars/自定义桶）；label 值不转义；
  采样率为启动时设置（无远程动态配置/父级采样）；ring 64 条、无父子 span。

## 4. 门禁

- `zig build test` rc=0（1543）；run.sh **32/32 + 59/59**；专项 e2e 全绿（fastcgi 12、otlp 21、
  observability 18×3、tools 28）；fmt **204 文件**；docs_check PASS；coverage gate PASS；
  code_size PASS；lint gate 43 文件 0 error/18 warning；算法注册表 24/24。

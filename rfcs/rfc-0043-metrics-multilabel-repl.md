# RFC-0043: metrics 多 label 集合 + `z repl` 最小 REPL

- 状态：**已实现（M3-26，2026-11-08）**
- 关联规范：§10.7.2（指标 labels/OTLP）、§17.1（工具链 `z repl`）
- 前置：RFC-0035（metrics labels）、RFC-0022（工具链）

## 1. metrics 多 label 集合（std/metrics.z / std/otlp.z）

- 新增 `MetricLabel{key,value}` + `metric_label(k,v)`；方法
  `counter_add_labels/gauge_set_labels/histogram_observe_labels`（+ 单例版）；旧单 label API 保留为
  1 元素集合包装（行为不变）。
- 聚合键 = `(name, 有序 label 集合)`（顺序不同视为不同序列，文档化）；每序列 **label ≤8**、
  key ≤32B / value ≤63B（内部复制）；**64 序列**容量（与无 label 序列共享），超限/非法 → `overflow++`
  并丢弃。
- 文本导出：`name_total{k1="v1",k2="v2"} value`（counter 保留 `_total`）；无 label 输出与旧版逐字节兼容。
- OTLP：dataPoint `attributes` 输出全部 label；无 label dataPoint 不输出 attributes（兼容旧 JSON）。
- 证据：metrics **8**（+4：多 label 渲染/有序聚合/label 上限/容量溢出）、otlp **8**（+2：多 attributes/
  无 label 兼容）；stdlib_extra **90**（+2）；observability **18×3**（multi-label 断言）；otlp **22×3**
  （stub 校验 2 attributes）。
- 限制：label 值不转义（Prometheus 文本原样；OTLP 仅 JSON 转义）；有序集合语义；无 exemplars/自定义桶。

## 2. `z repl`（§17.1，main.zig）

- `z repl`：最小定义/语句 REPL——定义（fn/struct/enum/error/const/import/interface/impl/trait/class/
  type）持久累积；其它语句累积进生成的 `fn main` 并**每次求值重放**（文档明确语义）；自动
  `import std.io;`；命令 `:help/:clear/:show/:quit`；编译失败打印诊断后继续；每次求值构建
  `/tmp/z_repl_session.z` 并运行。
- 证据：`tests/repl/run.sh` **4/4**（语句求值输出、定义持久+表达式 5、:clear、3 次输出一致）。
- 限制：语句重放（非增量状态）；无表达式自动打印/类型检查交互；仅定义与简单语句；无历史/补全。

## 3. 门禁

- `zig build test` rc=0；run.sh **36/36 + 61/61**；专项 e2e 全绿（repl 4/4、security 10/10、
  stdlib_extra 90、otlp 22×3、observability 18×3、profile 4/4 等）；fmt **213 文件**；
  docs_check PASS；coverage gate PASS；code_size PASS；lint gate 45 文件 0 error/21 warning。

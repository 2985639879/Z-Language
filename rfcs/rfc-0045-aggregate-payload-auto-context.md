# RFC-0045: 聚合错误 payload（≤16B flat）+ 模板自动上下文推断

- 状态：**已实现（M3-28，2026-11-08）**
- 关联规范：§6.1.5（错误 payload）、§18.1.4（XSS/自动上下文转义）
- 前置：RFC-0003（payload）、RFC-0041/0042（模板/上下文过滤）、RFC-0044

## 1. 聚合错误 payload（checker + codegen）

- checker `checkErrorPayloadType` 在标量/str/f64/char 快速路径外新增 `errorPayloadLayout` 保守布局：
  - 标量 bool/char 1B、int bits/8（对齐 min(…,8)）、f64 8B；
  - 固定数组 `[N]T`（T 标量）连续布局，总长 = N×elem_size ≤16；
  - **仅顶层 struct** 可作 payload：字段只允许标量/固定数组，按声明顺序自然对齐 + 尾部 padding；
    嵌套 struct/指针/str 字段/optional/error union/泛型实例 → 拒绝；
  - 超 16B 或非 flat → **E0606**「payload type too large or not a flat scalar aggregate (<=16 bytes, M4)」。
- codegen：payload 写/读路径本就通用 `sizeof(<ctype>)` + memcpy（构造、try/catch 整槽、match binding）；
  新增构造/binding 处 `_Static_assert(sizeof<=16 && _Alignof<=8)` 编译期兜底，槽仍 `_Alignas(8) uint8_t[16]`。
- 证据：checker **392**（+6：两字段/单字段 struct、`[4]i32` 16B 数组、>16B E0606、指针字段 E0606、
  str 字段/嵌套 struct E0606）、codegen **61**（+3）、pipeline **508**；e2e
  `tests/cases/error_payload_aggregate.z`（struct `{kind,detail}` → 79；`[2]i32` → 33）+
  负向 E0606（24B struct、指针字段）；run.sh **37/37 + 63/63**。
- 限制（M4）：仅顶层 flat struct/标量定长数组（无嵌套 struct、指针/str/dyn/optional/error union/
  泛型实例字段）；布局保守自然对齐；无 drop/所有权；槽 16B/8 对齐（`_Static_assert` 兜底）。

## 2. 模板自动上下文推断（std/template.z）

- 新增 `template_render_auto / template_render_auto_vars`：HTML 感知状态机
  `TEXT / TAG / ATTR_DQ / ATTR_SQ / SCRIPT / STYLE`：
  文本→HTML 转义；属性引号内（含未引号属性值）→ attr；`<script>`→JS 字符串；`<style>`→CSS；
  `<script>/<style>` 大小写不敏感、关闭标签恢复 TEXT；显式过滤器优先；`{{{}}}` raw 保持且 raw 后
  上下文保守回退 TEXT；未闭合/畸形按安全侧（attr/JS/CSS 不降级，未识别标签回退 HTML）。
- 默认 `template_render`/显式过滤器行为不变。
- 证据：template **21**（+7）；tests/security **12/12**（+2：`/auto` 文本+属性无原始注入、
  script 内 `\x3Cscript\x3E`）；stdlib_extra **93/93**（+2：四上下文精确输出、显式过滤优先）。
- 限制（M4）：非完整 HTML 解析器；无嵌套模板/控制流/继承；标签名内插值、畸形标签、SVG/MathML
  未建模；raw 后上下文重置；JS/CSS 转义假定字符串上下文。

## 3. 门禁

- `zig build test` rc=0（1637）；run.sh **37/37 + 63/63**；专项 e2e 全绿（security 12、stdlib_extra 93、
  repl 4、profile 4、pkg 17、otlp 22×3、observability 18×3 等）；fmt **216 文件**；docs_check PASS；
  coverage gate PASS；code_size PASS；lint gate 45 文件 0 error/21 warning。

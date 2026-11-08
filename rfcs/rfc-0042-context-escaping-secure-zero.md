# RFC-0042: 上下文感知转义 + secure_zero + L0011 raw 模板 Lint

- 状态：**已实现（M3-25，2026-11-08）**
- 关联规范：§18.1.4（XSS/上下文转义）、§18.2.4（敏感数据零化）、§19.2.5（安全 Lint）
- 前置：RFC-0041（CSRF/自动转义模板）、RFC-0012（安全审计）

## 1. 上下文感知转义（std/template.z）

- 显式上下文过滤器：`{{url:name}}`（RFC3986 percent，unreserved `A-Za-z0-9-._~` 保留，其余 UTF-8
  字节 `%XX` 大写）；`{{js:name}}`（JS 字符串转义：`\\ " ' < > &` 与控制符 → `\xNN`，`<`→`\x3C`
  防 `</script>`，**U+2028/U+2029 → `\u2028/\u2029`**）；`{{css:name}}`（保守 `\HH ` hex，仅
  `[A-Za-z0-9_-]` 原样）；`{{attr:name}}`（属性上下文 `&<>"'` + backtick/制表/换行/CR 实体化）。
- 未知过滤器 → `error.bad_syntax`；`{{{name}}}` raw 保持（raw 内容不解析过滤器）；默认 `{{name}}`
  仍 HTML 文本/属性转义。
- 证据：template 自测 **14**（+6：url/js/css/attr/未知过滤器/混合 raw）；tests/security **10/10**
  （`js_context_ok`：JS 行含 `\x3Cscript\x3E…`、无原始 `</script>`；`attr_context_ok`：
  `data-x="&lt;script&gt;…"`，3 次稳定）；stdlib_extra **88/88**（+3：template_filters_ok/
  template_filter_error_ok/secure_zero_ok）。
- 限制（M4）：过滤器需**显式**指定（无 HTML 解析器/自动上下文推断，调用方须放在正确上下文：
  JS 在引号字符串内、CSS 在字符串/标识符内、URL 用于 query/path 段）；raw 不过滤；CSS 保守转义较冗长。

## 2. 敏感数据零化（std/mem.z）

- `secure_zero(p: *mut u8, len: usize)`：逐字节清零 + 对清零内容做校验并把校验值经 runtime
  `zrt_static_slot_set(14)` 保存/恢复（可观察副作用，尽量阻止优化消除）；`secure_zero_str(s)`
  （仅调用方拥有的可写视图）；len=0 不改写任何字节。
- 文档注明 Z 暂无语言级 `volatile`（M4），实现为 **best-effort**。
- 证据：mem 自测 **8**（+2：整段清零、区间清零 + secure_zero_str 不影响区间外 / len=0 边界）。

## 3. L0011 raw 模板插值 Lint（lint_rules.zig）

- 行级扫描：同一定义行出现 `{{{`（raw 模板插值）→ warning
  「raw template interpolation '{{{' bypasses HTML escaping; only use with trusted HTML (`unsafe_html`)」；
  支持 `// lint:allow L0011` 豁免；跳过注释。
- 证据：lint_rules **22**（+4：raw 正例/字符串字面量/普通 `{{` 负例/豁免注释）；
  `tools/lint_gate.sh` → 45 文件 0 error / 21 warning（基线 18 + 3 处 raw 用法）。
- 限制：行级扫描；拼接构造可能漏报。

## 4. 门禁

- `zig build test` rc=0；run.sh **36/36 + 61/61**；专项 e2e 全绿（security 10/10、stdlib_extra 88、
  profile 4/4、http 40×3、fastcgi 12、otlp 21、observability 18×3 等）；fmt **213 文件**；
  docs_check PASS；coverage gate PASS；code_size PASS；lint gate 45 文件 0 error/21 warning。

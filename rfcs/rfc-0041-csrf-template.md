# RFC-0041: CSRF 防护 + 默认自动转义 HTML 模板（§18.1.4/§18.1.5）

- 状态：**已实现（M3-24，2026-11-08）**
- 关联规范：§18.1.4（XSS/模板默认转义）、§18.1.5（CSRF）、§11.2（模板渲染形态）、§18.2.3（密钥）
- 前置：RFC-0011/0021（HTTP）、RFC-0012（安全审计）、RFC-0014（标准库）

## 1. `std/template.z`（新）

- 语法：`{{name}}` → 查变量并 **HTML 转义**；`{{{name}}}` → 显式 raw（unsafe_html 语义）；`{{!comment}}`；
  未闭合 `{{` → `error.bad_syntax`。
- API：`template_render(tpl, name, value, out, cap)`、`template_render_vars(tpl, vars, n, out, cap)`、
  `TemplateVar` + `template_var()`、`template_escape_html(s, out, cap)`（独立可测）。
- 转义：`& < > " '` → `&amp; &lt; &gt; &quot; &#x27;`；未定义变量 → `error.undefined_var`；
  输出超 cap / 模板 > 64KiB → `error.too_large`；无堆分配。
- 证据：`std/template.z` 自测 **8**（escape/转义变量/raw/注释/多变量/未定义/cap/语法+上限）；
  tests/security `html_escaped_ok`（`<script>alert(1)</script>` → `&lt;script&gt;`，原串不出现）；
  stdlib_extra +3（escape/render 转义+raw/csrf）。
- 限制（M4）：无控制流/循环/继承/过滤器/嵌套；仅单层 name 变量；仅 HTML 文本/属性上下文转义
  （无 URL/JS/CSS 上下文感知）；定长缓冲。

## 2. CSRF（std/http_ext.z）

- `csrf_token_generate(secret, session_id, out, cap)`：`HMAC-SHA256(secret, session_id)` 小写 hex 64 字符
  （cap<64 → too_small；同 session 确定 → 可绑定会话做 double-submit）。
- `csrf_token_verify(secret, session_id, token)`：长度校验 + **常量时间**比较（diff OR 累积，不提前返回）。
- 文档：double-submit cookie（cookie 与表单/`X-CSRF-Token` 双携带并校验一致）、session cookie
  `HttpOnly; Secure; SameSite=Lax|Strict`、secret 从环境变量读取并轮换（§18.2.3）。
- 证据：自测 +3（确定性/不同 session 不同/verify 正误+长度/cap）；tests/security **8/8**（page 转义+
  隐藏 token；正确 token 200；错误/缺失 token 403 JSON；3 次稳定）。
- 限制（M4）：调用方负责 session/cookie 存储；token 对 (secret,session) 确定性，无随机 nonce/过期/
  轮换机制；无 TLS。

## 3. 门禁

- `zig build test` rc=0；run.sh **36/36 + 61/61**；专项 e2e 全绿（security 8/8、stdlib_extra 85、
  profile 4/4、http 40×3、fastcgi 12、otlp 21、observability 18×3 等）；fmt **213 文件**；
  docs_check PASS；coverage gate PASS；code_size PASS；lint gate 44 文件 0 error/18 warning。

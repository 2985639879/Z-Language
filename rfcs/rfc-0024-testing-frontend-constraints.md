# RFC-0024: §19.1 fuzz/diff/fixture + §11.2 静态资源/SPA + §5.2 约束强制 + §17.1 配置格式化

- 状态：**已实现（M3-3，2026-11-08）**
- 关联规范：§19.1（fuzz/diff_test/fixture）、§11.2（后端静态资源/HTML/SPA/转义）、
  §5.2（泛型接口约束）、§17.1（fmt 覆盖 .ztheme/z.pkg）、§10.5（HTTP streaming 最小版）
- 前置：RFC-0013（测试框架）、RFC-0011/0023（HTTP）、RFC-0019（泛型 interface）、RFC-0022（M3-1）

## 1. 测试框架（§19.1，pipeline + codegen）

| 能力 | 语义 |
|---|---|
| `#[fuzz]` | void 函数，0 参或 `i64`/`usize`/`str`；确定性 PRNG（`--seed`，默认 0）；默认 256 次（`--iters` 可调）；失败打印最小复现输入 `x=…, seed=N, iter=K`，停止该 fuzz 并 failed++ |
| `#[diff_test]` | `foo` vs 同模块 `foo_ref`（同签名，返回标量/str）；随机输入比较，失败打印 input/expected/actual |
| fixture | 模块级 `before_all/after_all`（每模块一次）、`before_each/after_each`（每个 test/fuzz/diff 前后），无参 void，缺失跳过 |
| CLI | `z test --fuzz/--diff/--seed N`（`--filter/--bench/--iters` 不变）；默认 `z test` 同时跑 test/fuzz/diff；输出合同 `test: N passed, M failed, K skipped` |

- e2e：`tests/testing/` 14/14（含 fuzz/diff 通过、失败最小输入、fixture 顺序、diff mismatch）。

## 2. 后端静态资源（§11.2，std/frontend.z）

- `html_file(res, path)` / `html_file_with_headers`：≤8MiB、`text/html; charset=utf-8`、
  默认安全头（nosniff / no-referrer / X-Frame-Options DENY），可按行覆盖同名头。
- `static_dir(res, root, url_path) -> !bool`：安全路径（拒 `..`/绝对路径/反斜杠/NUL/URL 解码遍历/
  %00）、按扩展名 Content-Type（html/css/js/json/svg/png/jpg/jpeg/ico/wasm/txt/octet-stream）、
  Content-Length、`Cache-Control: public, max-age=3600`；缺失 false（404 由调用方）。
- `frontend_mount_spa(req, res, root, url_path, fallback) -> !bool`：静态命中服务；否则
  Accept 含 text/html → fallback；否则 false。
- `html_escape(buf, cap, s)`：`& < > " '` 实体，只写完整实体，返回逻辑长度（>cap = 截断）。
- `tools/gen_embed_assets.sh`：目录 → `pub fn get(path) -> ?str` Z 源码表（构建期生成；
  编译期 embed 为 M4）；生成结果 `z check` 通过。
- e2e：`tests/frontend/` 17/17（200+安全头、覆盖头、CSS/JS Content-Type/Cache-Control/Content-Length、
  404、三种遍历拒绝、SPA fallback/JSON 404、escape）。

## 3. 泛型接口约束（§5.2，checker）

- `fn f<T: Shape>` / `struct S<T: Shape>` / 泛型方法/泛型 interface 实例化时强制：目标类型必须有
  `impl Shape for T`，逐方法核对（Self→目标实例、T 替换、参数/可变性/返回）；未满足 → E0501
  于实例化点，消息含类型/接口/全部缺失方法名/签名 mismatch 摘要/`no impl ... found`。
- 多约束 `T: A + B`：逐个检查，全部缺失各报一条；内置约束 Copy/Numeric/Ordered/Equatable 不变；
  未知名约束仍接受（保守）。
- 测试：checker **331**（+10）；`tests/negative/E0501_interface_constraint.z`（负向 corpus 52）。
- 限制：无 `where`/关联类型/带参泛型接口约束（约束语法仅标识符）；签名比较无 variance。

## 4. 配置格式化（§17.1，tooling）

- `z fmt` 新增 `.ztheme`（`theme/default.ztheme`）与 `z.pkg`（仓库根）canonical 格式化：
  theme 4 空格缩进/注释保留/空行规范/源顺序保持/语义自检（block+key+value 多重集）；
  z.pkg TOML 子集（表顺序 package→build→dependencies→zig-dependencies→compiler→trust、`k = v`、
  内联表/数组、注释保留、重复表/键拒绝、语义自检）。
- `z fmt <目录>` 现在也收集 `.ztheme` 与目录根 `z.pkg`；`tools/fmt_check.sh` 扫描两者。
- 测试：fmt **202**；tools e2e **25/25**（含 ztheme/z.pkg 语义保持与幂等）。

## 5. HTTP 响应非阻塞队列 + 参数 + 流式最小版（runtime，§10.5）

- worker 不再阻塞 send：响应序列化进 per-connection pending 缓冲（≤8MiB wire），reactor 用
  EPOLLOUT 非阻塞发送；慢客户端不占 worker；超限/5s 未排空关闭连接并计数。
- env：`ZRT_HTTP_MAX_CONNS`（4096）、`ZRT_HTTP_IDLE_MS`（5000）、`ZRT_HTTP_WORKERS`（env > 参数 > 默认）。
- 流式最小 API：`zrt_http_res_stream_begin/write/end`（≤1MiB 有界累积，`stream_write` 不阻塞，
  超限返回 `ZRT_ERR_HTTP_BACKPRESSURE`；非真 chunked 流式，M4）。
- 自测：`test_zrt_http_epoll2.c` **52/0**（慢客户端不阻塞他请求/1MiB/8MiB 上限/MAX_CONNS/IDLE_MS/
  WORKERS/stream 背压）；回归 epoll 36/0、http 91/0、tests/http 40×3、ws 54/0。

## 6. 门禁

- `zig build test` rc=0；`tests/run.sh` 29/29+52/52；专项 e2e 全绿（新增 frontend 17/17）；
  fmt 158 文件；docs_check PASS；code_size PASS；runtime epoll 36/0 + epoll2 52/0。

## 7. 限制

- fuzz 无覆盖率引导/结构化输入生成器（M4）；diff_test 需 `foo_ref` 命名约定。
- 静态资源无模板引擎/编译期 embed/Range/ETag/gzip/目录列表（M4）。
- 约束语法仅标识符、无 where/关联类型；未知约束名保守接受。
- `.ztheme` 仅结构级语义校验；TOML 为清单子集。
- HTTP streaming 为缓冲累积非真流式；单 reactor + 同步 handler。

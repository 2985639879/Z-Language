# RFC-0048: headless UI 运行时 + std.gui + `.zui`→UI 构建器

- 状态：**已实现（M3-31，2026-11-08；headless framebuffer；X11/Windows/GPU M4）**
- 关联规范：§11.1（UI 运行时）、§11.1.7（.zui 编译期转换）、§11.2（声明式 UI）
- 前置：RFC-0011（zui 解析/emit-z）、RFC-0044

## 1. C 运行时（runtime/zrt.c，headless framebuffer）

- `zrt_ui_*`：open/close/width/height/clear/fill_rect/draw_text/pixel/present/poll/poll_raw/
  inject_key/inject_mouse/inject_close/frame_count/error。
- framebuffer w*h u32 0xAARRGGBB 行主序，初始透明黑；open 校验 1..4096（ZRT_UI_MAX_DIM）；
  clear/fill_rect int64 裁剪；pixel 越界 0；draw_text 内置**原创 5x7 ASCII 位图字体**（95 字形
  32..126、非 ASCII→'?'、scale≥1、advance 6*scale、逐像素裁剪）。
- 事件：每 UI 64 环形 + per-UI mutex；kind 1=key/2=mouse/3=close；poll 1/0/-1；poll_raw 5×i32
  Z 绑定；满环丢最旧；句柄槽位 ≤64，close 后 no-op/poll=-1；错误码 -4030..-4034（UiOpen/UiSize/
  UiHandle/UiEvent/UiIo，`zrt_ui_error()`）。
- 证据：`runtime/test_zrt_ui.c` **60 checks / 0 failures**（host+musl，3 次稳定）。

## 2. `std/gui.z`（声明式 Node 树/布局/渲染/事件）

- 模型：`Kind`（window/row/column/label/button/input/list/text/image/spacer/custom/checkbox）、
  `Arg`/`Prop`/`EventBinding`/`Node`/`UiHandle`/`GuiEvent`。
- **语言限制适配**：Z 不支持 `Type.method()` 静态方法/enum 变体表达式 → 模块级函数
  `node_new/node_component`、`kind_*()`、`prop_*`/`arg_*`；实例方法 `setProp/setBinding/setEvent/
  addChild` 保留；`addChild` 深拷贝到堆（局部 child 悬垂安全）；Node 的 props/events/children 用
  heap 指针数组内部存储。
- layout：window 默认 320x200（size/width/height 优先）、row/column 栈式 + padding/内在尺寸；
  render：背景/border/label/button/input/list/image/custom/checkbox 文本；颜色
  `#RRGGBB`/`#AARRGGBB`/num；事件树绑定派发；`gui_register_handler/gui_dispatch`。
- 证据：std/gui 单测 **8**；`tests/ui` **12/12 ×3**（gui_demo：mount/layout/render/pixel 断言/
  inject mouse+key/handler dispatch/frame_count/close）。

## 3. `.zui` emitter 对齐（compiler/src/zui.zig）

- emitter 从旧 `Node.new/Kind.window/实例方法` 改为实际模块级 API：`gui.node_new(gui.kind_window())`、
  `gui.node_set_prop((&mut n) as *mut gui.Node, ...)`、`gui.node_add_child`、f64 字面量、显式
  `as []gui.Arg` cast、补齐所有 `;`；checkbox → `gui.kind_checkbox()`；zui 单测 **19**。
- `z ui emit-z <file> [-o OUT]`（Lead 接线）：OUT 输出与 stdout 一致；e2e `tests/ui/zui_run.sh`
  emit 两次幂等 + `-o` 输出 cmp + `import gui;`→`import std.gui as gui;`（e2e 约定）→ 追加 main
  （mount/layout/render、像素断言 bg `#112233`、label 文本像素、inject mouse/key、register/dispatch
  handler、frame_count、close）→ 构建运行 3 次，全部 PASS。

## 4. 门禁

- `zig build test` rc=0（1637）；run.sh **37/37 + 63/63**；专项 e2e 全绿（ui **12/12**、http2 17/17、
  security 12、stdlib_extra 93、repl 4、profile 4、pkg 17、otlp 22×3、observability 18×3 等）；
  fmt **222 文件**；docs_check PASS；coverage gate PASS；code_size PASS；
  lint gate 46 文件 0 error/23 warning；runtime UI 60/0。
- 限制（M4）：headless（无真实窗口/X11/Windows/GPU）；5x7 ASCII 字体；简单 row/column 栈式布局、
  无滚动/裁剪容器/主题/IMU/IME/DPI；Node 树不释放；事件仅 inject_*；全 framebuffer 扫描在 headless
  后端曾崩溃（e2e 缩小到 label 区域并记录）。

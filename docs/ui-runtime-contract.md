# UI 运行时契约（M3-31，headless framebuffer 第一版）

> Lead 定义，runtime/stdlib/tooling 并行实现必须严格遵守。X11/Windows 原生后端为 M4；
> 本版为 **headless framebuffer**（可测试像素/事件），`.zui` emit-z 生成代码目标为 `std.gui`。

## 1. C 运行时 API（runtime/zrt.h / zrt.c，新 `zrt_ui_*`）

```c
typedef struct { int32_t kind; /* 0=none 1=key 2=mouse 3=close 4=resize */
                 int32_t a,b,c,d; } zrt_ui_event;
// handle: 0 表示失败；所有函数对 0 handle 为 no-op/0。
uint64_t zrt_ui_open(int32_t w, int32_t h, const char* title);
void     zrt_ui_close(uint64_t ui);
int32_t  zrt_ui_width(uint64_t ui);   int32_t zrt_ui_height(uint64_t ui);
void     zrt_ui_clear(uint64_t ui, uint32_t rgba);
void     zrt_ui_fill_rect(uint64_t ui, int32_t x, int32_t y, int32_t w, int32_t h, uint32_t rgba);
void     zrt_ui_draw_text(uint64_t ui, int32_t x, int32_t y, const char* s, uint32_t rgba, int32_t scale);
uint32_t zrt_ui_pixel(uint64_t ui, int32_t x, int32_t y);   // 0xAARRGGBB
void     zrt_ui_present(uint64_t ui);                       // headless: 记录帧计数
int32_t  zrt_ui_poll(uint64_t ui, zrt_ui_event* out);       // 1=有事件 0=无 -1=关闭
void     zrt_ui_inject_key(uint64_t ui, int32_t key);
void     zrt_ui_inject_mouse(uint64_t ui, int32_t x, int32_t y, int32_t buttons);
void     zrt_ui_inject_close(uint64_t ui);
uint64_t zrt_ui_frame_count(uint64_t ui);
```

- framebuffer：`w*h*4` 字节 RGBA（内部大端无关的 0xAARRGGBB 打包，按 u32 存储），初始化透明黑；
  `fill_rect` 裁剪到边界；`draw_text` 内置 5x7 ASCII 位图字体（32..126），scale≥1，越界裁剪。
- 事件队列：环形 64 条，注入/poll 线程安全（mutex）；headless 无真实事件源。
- 错误码：`ZRT_ERR_UI` 段 -4030..-4039（open 失败 -4030、非法尺寸 -4031 等），文档化。

## 2. `std/gui.z`（stdlib，与 zui emit-z 生成代码完全匹配）

```z
pub enum Kind { window, row, column, label, button, input, list, text, image, spacer, custom }
pub struct Arg { tag: i32, text: str, num: f64 }
pub struct Prop { tag: i32, text: str, num: f64, ident: str, call_name: str, args: [8]Arg, arg_count: usize }
pub struct Node {
    kind: Kind, name: str, label: str, id: str, key: str,
    props: [8]Prop, prop_count: usize,
    events: [8]EventBinding, event_count: usize,
    children: [16]*Node, child_count: usize,
    x: i32, y: i32, w: i32, h: i32,
}
pub fn Node.new(kind: Kind) -> Node
pub fn Node.component(name: str) -> Node
pub fn Node.setProp(self: *Node, key: str, value: Prop) -> void
pub fn Node.setBinding(self: *Node, name: str) -> void
pub fn Node.setEvent(self: *Node, name: str, handler: str) -> void
pub fn Node.addChild(self: *Node, child: Node) -> void   // 值拷贝到堆，子指针归 root 生命周期

pub fn Prop.text(s: str) -> Prop; Prop.num(n: f64) -> Prop; Prop.ident(s: str) -> Prop;
pub fn Prop.call(name: str, args: *const [8]Arg ...) -> Prop;  // 具体签名由 stdlib 定，需支持 emit-z 生成的 `gui.Prop.call("x", &[_]gui.Arg{...})`
pub fn Prop.size(w: f64, h: f64) -> Prop; Prop.raw(s: str) -> Prop;
pub fn Prop.arg_text(s: str) -> Arg; Prop.arg_num(n: f64) -> Arg; Prop.arg_ident(s: str) -> Arg; Prop.arg_call(...) -> Arg;

pub fn gui_mount(root: Node) -> UiHandle            // 打开 framebuffer（宽高取 window props，默认 320x200）
pub fn gui_layout(root: *Node) -> void              // row/column 简单栈式布局；window 设置 root.w/h
pub fn gui_render(root: *Node) -> void              // 绘制背景/label/button/input（text 字体）
pub fn gui_pixel(x: i32, y: i32) -> u32
pub fn gui_present() -> void
pub fn gui_poll() -> ?GuiEvent                      // kind/key/mouse
pub fn gui_inject_key(key: i32) -> void
pub fn gui_inject_mouse(x: i32, y: i32, buttons: i32) -> void
pub fn gui_inject_close() -> void
pub fn gui_close() -> void
pub fn gui_register_handler(name: str, h: fn () -> void) -> void
pub fn gui_dispatch(name: str) -> void              // 按事件绑定名调用已注册 handler
pub fn gui_frame_count() -> u64
```

- `setProp` 识别：`width`/`height`/`x`/`y`/`text`/`bg`/`fg`/`padding`/`font_size` 等；颜色接受
  `#RRGGBB`/`#AARRGGBB` 字符串或 num；未知 prop 存 raw 不报错。
- `setBinding` 存 binding 名，渲染时显示为占位文本。
- 事件：`on_click`/`on_key` 等名称+handler 名存入 events；`gui_dispatch` 供测试/运行时调用。

## 3. tooling

- `z ui emit-z` 现有生成代码必须能对 `std/gui` 编译通过（若签名不符，改 emitter；不改 .zui 语法）。
- 新增 `tests/ui/`：`.zui` fixture → `z ui emit-z` → 生成 `module ui.x; import gui;` 的 Z 文件（测试时
  临时把 `import gui` 解析到 `std/gui.z`：可用 `z build` 的自定义 module? 采用简单方式：e2e 把生成文件
  放在 std 可解析位置或复制并改 import 为 `import std.gui`；tooling 决定并文档化）→ headless 构建运行：
  断言 `gui_pixel` 颜色、`gui_draw text` 像素、inject mouse/key → handler 计数、frame_count>0；3 次稳定。
- 更新 gui/README 与文档（Lead 同步矩阵）。

## 4. 分工

- runtime：C API + headless framebuffer/字体/事件 + `runtime/test_zrt_ui.c`。
- stdlib：`std/gui.z`（Node/Layout/Render/事件/注入/handlers）+ `tests/ui/` fixture 程序 + 单测。
- tooling：zui emitter 对齐 std.gui + `tests/ui/` e2e（生成/编译/像素断言）+ 文档更新。

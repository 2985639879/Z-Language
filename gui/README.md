# gui/ — `.zui` → std.gui headless UI

> 状态（M3-31，诚实）：**`.zui` 解析/格式化/`z ui dump`/`z ui emit-z` 与
> headless UI 运行时（`std/gui.z` + runtime `zrt_ui_*`）已可用**；窗口系统后端
> （X11/Win32）与真实输入源为 **M4**。没有桌面窗口：渲染到内存 framebuffer，
> 可断言像素、注入事件，适合 CI。
>
> 规范：`language-spec/Z-Language-Spec-v8.0.md` §11.1/§11.3/§15.1/§3.1/§11.1.8；
> 契约：[`docs/ui-runtime-contract.md`](../docs/ui-runtime-contract.md)。

## 1. 状态矩阵

| 能力 | 里程碑 | 状态 | 入口 |
|---|---|---|---|
| `.zui` 词法/语法（独立于 Z） | M1 | ✅ | `compiler/src/zui.zig` |
| `.zui` 规范化格式（4 空格、属性排序、行长 100） | M1 | ✅ | `z fmt file.zui` |
| `z ui dump`（AST 树） | M1 | ✅ | `z ui dump file.zui` |
| `z ui emit-z`（编译期转 Z builder） | M1/M3-31 | ✅ 对齐 `std/gui` | `z ui emit-z file.zui` |
| 结构/属性/嵌套/for-key 校验 E0801–E0807 | M1 | ✅ | `zui.validate`（dump/emit-z） |
| `std/gui.z` Node/Prop/Layout/Render/事件 | M3-31 | ✅ headless | `std/gui.z` |
| runtime `zrt_ui_*` framebuffer/事件 | M3-31 | ✅ headless | `runtime/zrt.c` |
| `.zui` → 像素级 e2e | M3-31 | ✅ | `tests/ui/zui_run.sh` |
| X11/Win32 原生后端、真实键鼠/IME/DPI | M4 | ⛔ | 规划 |
| `.ztheme` 解析/Lint/主题切换 | M4 | ⛔ | `theme/default.ztheme` |

## 2. `.zui` 语言（实现摘要）

`.zui` 不是 Z：只有组件/属性/嵌套/`for`，值只能是字符串、数字、路径、元组、调用。
属性顺序：`id` → 结构 → 样式 → `bind` → `on_*`；`z fmt` 是唯一权威格式。
组件：`window row column label button input list checkbox spacer` + 导入自定义组件；
叶子组件不得有子组件；嵌套深度只有容器计层（≤4）；`for` 必须带 `key:`。
诊断：E0801（属性顺序 warning）/E0802（未解析绑定 note）/E0803（深度）/E0804（for key）/
E0805（表达式体）/E0806（语法）/E0807（重复属性 warning）。详见
`compiler/src/zui.zig` 头部与 `language-spec` §11.1。

## 3. `z ui emit-z` 生成契约（对齐 `std/gui.z`）

生成代码是普通 Z（每条语句带 `;`），`module ui.<stem>;` + `import gui;`。
由于当前 Z 不支持 `Node.new`/`Kind.window` 这类静态方法/枚举变体表达式，
`std/gui.z` 提供模块级构造器，emitter 与之对齐：

| `.zui` | 生成代码 |
|---|---|
| `label "文本"` | `n.label = "文本";` |
| `padding: 24` | `gui.node_set_prop((&mut n) as *mut gui.Node, "padding", gui.prop_num(24.0));` |
| `style: font.title` | `gui.node_set_prop((&mut n) as *mut gui.Node, "style", gui.prop_ident("font.title"));` |
| `bind: state.x` | `gui.node_set_binding((&mut n) as *mut gui.Node, "state.x");` |
| `on_click: h` | `gui.node_set_event((&mut n) as *mut gui.Node, "on_click", "h");` |
| `size: (420, 560)` | `gui.node_set_prop((&mut n) as *mut gui.Node, "size", gui.prop_size(420.0, 560.0));` |
| 子节点 | `gui.node_add_child((&mut parent) as *mut gui.Node, child);` |
| 任意组件 | `var n = gui.node_new(gui.kind_window());`（custom: `gui.node_component("X")`） |
| `for item in xs key: item.id` | `for item in xs { ...; n.key = "item.id"; }` |
| 调用值 `f(1, x)` | `gui.prop_call("f", (&[_]gui.Arg{gui.arg_num(1.0), gui.arg_ident("x")}) as []gui.Arg)` |

emitter 生成 **模块级函数**：`gui.node_set_prop/node_set_binding/node_set_event/node_add_child`
（实例方法 `Node.setProp/...` 虽在 std/gui 保留，emitter 不使用）。`n.name/n.label/n.id/n.key`
是 pub 字段，直接赋值。`gui.prop_*`/`gui.arg_*` 为模块级构造器
（`Prop.call(name, args: []Arg)` 接收 slice；emitter 用 `(&[_]gui.Arg{...}) as []gui.Arg`
显式转换——编译器不接受对 `&[_]...` 直接 `[0..]` 切片）。

### 3.1 e2e 约定（`tests/ui/zui_run.sh`）

生成文件引用逻辑模块 `gui`；测试项目没有该模块，因此 e2e 在生成文件里把
`import gui;` 改写为 `import std.gui as gui;`（并补 `import std.io;`），再追加测试
`main`：`gui_mount` → `gui_layout` → `gui_render` → `gui_present` → 像素断言
（默认背景 + 文本非背景像素）→ inject mouse/key → `gui_poll` → 注册并 dispatch
`on_click` handler → `frame_count` → close。脚本还会断言 emit-z 两次输出字节相同，
并运行 3 次。产物只在临时目录，不污染仓库。

## 4. headless 运行时（`std/gui.z` + runtime）

- framebuffer：窗口宽高来自 `size`/`width`/`height` props，默认 320×200；
  像素格式 0xAARRGGBB；`gui_pixel(x,y)` 读像素；`gui_present()` 记录帧计数。
- 布局：window 下 row/column 简单栈式布局；label/button/input 有内建高度与内边距。
- 绘制：window/row/column 背景、label/text 5×7 ASCII 字体、button/input 矩形+边框+文本；
  颜色 prop（`bg`/`fg`/`border`）由 stdlib 解析（见限制）。
- 事件：`gui_inject_key/mouse/close` 进入 runtime 环形队列，`gui_poll()` 读取；
  `gui_register_handler(name, fn)` + `gui_dispatch(name)` 供测试/运行时调用。
- 生命周期：`gui_mount(root)` 打开 framebuffer 并保存 root 拷贝；`gui_close()` 释放。

## 5. 命令 / 路径

```bash
z fmt examples/todo.zui
z fmt --check examples std gui
z ui dump examples/todo.zui
z ui emit-z examples/todo.zui
sh tests/ui/zui_run.sh          # M3-31 e2e（emit/import/像素/事件/handler/3 次）
tools/fmt_check.sh
```

实现路径：`compiler/src/zui.zig`（解析/fmt/emit-z）、`std/gui.z`（Node/布局/渲染/事件）、
`runtime/zrt.c`（`zrt_ui_*`）、`tests/ui/`（e2e）、`theme/default.ztheme`（令牌）。

## 6. 已知限制 / M4

1. **无 X11/Win32 原生窗口**、无真实键鼠/IME/DPI/无障碍；headless 仅测试后端。
2. 无真实事件循环/命中测试/焦点环；事件需手动 inject/poll/dispatch。
3. 布局仅 row/column 栈式，无 flex/滚动/裁剪/文本换行/度量缓存；字体仅 ASCII 5×7。
4. 主题 `.ztheme` 未实现解析/切换；颜色 prop 受 stdlib 当前 prop key 存储实现限制
   （`node_prop_color` 依赖 key 匹配，当前可能只生效部分内建 key；e2e 用默认背景断言）。
5. Node 树在 mount 生命周期内不释放；无增量重绘/脏矩形。
6. 自定义组件 prop/事件接口校验、for key 稳定性校验留 M4。

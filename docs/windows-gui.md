# Z 语言在 Windows 上的窗口程序

> 状态：**已实现（M3-76）** —— Z 源码可直接交叉编译成 Win32 窗口程序（PE32+ x86-64）。
> 参见 RFC-0086 与 `tests/wingui/run.sh`（7/7）。

## 1. 用法

```bash
# 交叉编译成 Windows 可执行文件（真实窗口 + GDI，不是控制台玩具）
./z build examples/win_gui.z -o win_gui.exe --target x86_64-windows-gnu
```

产出的 `win_gui.exe` 导入 `USER32.dll` / `GDI32.dll` / `KERNEL32.dll`，包含
`RegisterClassA`、`CreateWindowExA`、`ShowWindow`、`BeginPaint`/`EndPaint`、`TextOutA`、
`StretchDIBits`、`PeekMessageA`/`DispatchMessageA`、`CreateDIBSection`、`UpdateWindow`、
`InvalidateRect`、`DestroyWindow`、`GetModuleHandleA`（`tests/wingui` 逐项断言）。

**同一份 Z 源码**在 Linux 上也能跑（走运行时的 headless 后端），所以窗口逻辑可以在 CI 里
无 GUI 地验证：`./z run examples/win_gui.z` → `window closed`。

## 2. 程序怎么写

Z 程序只调用运行时契约 `zrt_ui_*`（`std/gui.z` 已导出这些 extern）：

```z
import std.gui;

fn main() -> i32 {
    let ui = gui.zrt_ui_open(640, 400, "Z on Windows");
    gui.zrt_ui_clear(ui, 0x00101828);
    gui.zrt_ui_fill_rect(ui, 20, 20, 600, 60, 0x00204060);
    gui.zrt_ui_draw_text(ui, 32, 40, "Hello from Z!", 0x00FFFFFF, 2);
    gui.zrt_ui_present(ui);
    // ... 事件循环：zrt_ui_poll_raw 取 {kind,a,b,c,d}
    gui.zrt_ui_close(ui);
    return 0;
}
```

| 运行时函数 | Windows 上的实现 |
|---|---|
| `zrt_ui_open` | `RegisterClassA` + `CreateWindowExA(WS_OVERLAPPEDWINDOW)` + 离屏 DIB + `ShowWindow` |
| `zrt_ui_clear` / `fill_rect` | 直接写 32 位 `0xAARRGGBB` 帧缓冲 |
| `zrt_ui_draw_text` | GDI `TextOutA`（Consolas，`scale` 决定字号） |
| `zrt_ui_pixel` | 读帧缓冲 |
| `zrt_ui_present` | `InvalidateRect` + `UpdateWindow`（`WM_PAINT` 里 `StretchDIBits` 上屏） |
| `zrt_ui_poll_raw` | `PeekMessageA` 泵消息 + 键盘/鼠标/关闭事件队列（非阻塞，不吞 `WM_QUIT`） |
| `zrt_ui_inject_*` | 无头测试用的事件注入（与 Linux 后端同语义） |

## 3. 实现位置

- `runtime/zrt_win.c`：**Windows 运行时子集**（内存 / panic / 字符串 / stdio / argv /
  错误名表 / 静态槽 / 字符串搜索 / UI 后端）。`compiler/src/pipeline.zig` 在目标三元组含
  `windows` 时用它替代 POSIX 的 `zrt.c`，并跳过 `-pthread`、追加 `-luser32 -lgdi32 -lkernel32`。
- `examples/win_gui.z`：示例程序。
- `tests/wingui/run.sh` + `tests/wingui/pe_imports.py`：门禁（PE 头 + 导入表逐项断言 + Linux headless 运行）。

## 4. 限制（M4，如实）

- Windows 运行时目前只有上述子集：**没有网络、线程/spawn、文件系统扩展**（这些在 Linux 上
  由 `zrt.c` 提供）；要在 Windows 上用它们，需要把 POSIX 层逐个移植（Win32 sockets、
  thread pool / fibers）。
- 只有 GDI 立即模式绘制 + DPI 未适配（等比缩放靠 `scale` 参数），无 Direct2D/DirectWrite、
  无 IME、无高 DPI 感知声明、无 OpenGL/Vulkan。
- 事件只有 key/mouse/close（resize 保留未实现）；无剪贴板、拖放、菜单、对话框。
- 只交叉编译验证（PE 头 + 导入表 + headless 运行），**未在真实 Windows 机器上运行过**；
  首个真机验证（窗口是否显示、文字是否渲染）仍是待办。
- 编译仍依赖 `zig cc`（编译器自举见 `docs/self-hosting.md`）。

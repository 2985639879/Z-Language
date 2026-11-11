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

## 4. Windows 运行时覆盖（M3-77 补齐）

`runtime/zrt_win.c` 现在覆盖 Z 程序实际用到的全部运行时面（判据：**59 个语料程序全部**交叉
编译通过，见 `tests/winrt/run.sh`）：

| 能力 | Windows 实现 | 判据 |
|---|---|---|
| 内存 / panic / 打印 / 字符串 / argv | malloc、ExitProcess、stdio | 语料全量 |
| 错误名表 / 模块静态槽 / 字符串搜索 | 与 POSIX 同表结构 + 标量搜索 | 语料全量 |
| 文件 I/O（`zrt_file_*`） | `CreateFileA`/`ReadFile`/`WriteFile`/`GetFileAttributesExA` | `examples/tls_probe.z` 读信任锚 |
| 环境变量 / 单调与墙上时钟 | `getenv` / `QueryPerformanceCounter` / `GetSystemTimeAsFileTime` | 语料全量 |
| 原子量（i32/i64/bool） | C11 `<stdatomic.h>` | `tests/cases` 原子用例 |
| mutex / condvar | `CRITICAL_SECTION` / `CONDITION_VARIABLE` | 并发语料 |
| scope / spawn / detach / cancel | `CreateThread` + TLS scope 栈 + `InterlockedExchange` 取消位 | `channels.z` 等 |
| channel（有界环 + 阻塞 send/recv + try_* + close + select2） | 临界区 + 条件变量 | `channels.z` |
| 随机字节 | `BCryptGenRandom`（系统 CSPRNG） | TLS 客户端 |
| TCP 客户端（`zrt_net_*`） | **WinSock2**（`getaddrinfo`/`connect`/`send`/`recv`/`setsockopt`） | `examples/tls_probe.z` 导入 `WS2_32.dll` |
| UI / 窗口 + GDI | 本文 §2 | `tests/wingui` 7/7 |
| **HTTP/1.1 服务端** | `zrt_http_server_*`（**线程/连接**模型：`bind`/`listen`/`accept` + 每连接一个线程；请求行+头+Content-Length 体解析；`Connection: close`） | `tests/winrt`：`tests/http/server_main.z` 交叉编译 + 导入 `WS2_32` 的 `listen`/`accept` |
| **WebSocket 服务端** | `zrt_ws_accept_key`（自带 SHA-1 + base64）/`zrt_ws_send`/`zrt_ws_recv`/`zrt_ws_close`（RFC 6455 帧，掩码解码） | `tests/winrt`：`tests/ws/server_main.z` 交叉编译 |

**因此 TLS 1.3 / HTTPS 客户端（`std.tls13_client`、`std.http_client`）现在也能编译成 Windows
程序**：`examples/tls_probe.z` 的 PE 导入表含 `WS2_32.dll` 与 `bcrypt.dll`。

## 5. 限制（M4，如实）

- **服务端是「线程/连接」模型（M3-79）**，不是 epoll/IOCP 反应堆：适合开发与小规模并发，
  **不具备** POSIX 反应堆的 1 万连接目标；`ZRT_HTTP_MAX_CONNS` 生效，但 `ZRT_HTTP_REACTORS`/
  空闲超时等调参在 Windows 上被忽略。
- HTTP 解析刻意做小：请求行 + 头 + `Content-Length` 体；**无 chunked、无 HTTP/2、无压缩**；
  每个响应都 `Connection: close`（合法但非持久连接）。
- **X11、io_uring、线程池、`select` 反应堆**仍未移植。
- 只有 GDI 立即模式绘制 + DPI 未适配（等比缩放靠 `scale` 参数），无 Direct2D/DirectWrite、
  无 IME、无高 DPI 感知声明、无 OpenGL/Vulkan。
- 事件只有 key/mouse/close（resize 保留未实现）；无剪贴板、拖放、菜单、对话框。
- 只交叉编译验证（PE 头 + 导入表 + headless 运行），**未在真实 Windows 机器上运行过**；
  首个真机验证（窗口是否显示、文字是否渲染）仍是待办。
- 编译仍依赖 `zig cc`（编译器自举见 `docs/self-hosting.md`）。

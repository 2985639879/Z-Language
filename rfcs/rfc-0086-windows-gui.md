# RFC-0086: Z 语言支持 Windows 窗口程序

- 状态：**已实现（M3-76，2026-11-11）**
- 关联规范：§15.1（Windows GUI）、§11（UI 运行时契约）、§7.4.2（交叉编译目标）
- 详见 [`docs/windows-gui.md`](../docs/windows-gui.md)

## 1. 问题

此前 Z 只能产出 Linux 程序：`z build` 的目标只有三个 Linux 三元组，`runtime/zrt.c` 直接
`#include <pthread.h>/<unistd.h>/<arpa/inet.h>`，无法为 `x86_64-windows-gnu` 编译；
而使用 Win32 窗口的是 `zide`（**Zig** 写的 IDE），不是 Z 语言程序本身。

## 2. 实现

1. **目标三元组**：`z build --target x86_64-windows-gnu`（`compiler/src/main.zig` 白名单）。
2. **Windows 运行时子集** `runtime/zrt_win.c`（新文件）：内存（`zrt_alloc/free/realloc` +
   §9.4 计数）、panic/边界/溢出、`zrt_print*`、`zrt_str_make`、argv、错误名表
   （`zrt_register_errors`/`zrt_error_name`）、模块静态槽、字符串搜索
   （`zrt_str_find_naive/simd/…_at`/`zrt_find*`），以及 **`zrt_ui_*` 的 Win32 后端**。
3. **UI 后端（Win32 + GDI）**：`RegisterClassA`/`CreateWindowExA`/`ShowWindow`，离屏
   `CreateDIBSection` 帧缓冲（32 位 `0xAARRGGBB`），`WM_PAINT` 用 `StretchDIBits` 上屏，
   `TextOutA` 画字，`PeekMessageA` 非阻塞泵 + 键鼠/关闭事件队列（与 Linux 后端同一契约，
   kind 0=无 1=键 2=鼠标 3=关闭）。
4. **链接**：Windows 目标跳过 `-pthread`，追加 `-luser32 -lgdi32 -lkernel32`。

## 3. 证据（`tests/wingui` → 7/7）

- `z build examples/win_gui.z -o win_gui.exe --target x86_64-windows-gnu` → 215,552 字节；
- PE 头：`MZ` + `PE\0\0`，machine `0x8664`，optional magic `0x20b`（PE32+）；
- 导入 DLL：**USER32.dll / GDI32.dll / KERNEL32.dll**（另有 api-ms-win-crt-*）；
- 导入 API 逐项断言（14 项全中）：`RegisterClassA`、`CreateWindowExA`、`ShowWindow`、
  `BeginPaint`、`EndPaint`、`TextOutA`、`StretchDIBits`、`PeekMessageA`、`DispatchMessageA`、
  `CreateDIBSection`、`UpdateWindow`、`InvalidateRect`、`DestroyWindow`、`GetModuleHandleA`；
- 同一份 Z 源码在 Linux headless 后端跑通（`./z run examples/win_gui.z` → `window closed`）。

## 4. 限制（M4）

Windows 运行时只有上述子集（无网络/线程/文件系统扩展）；仅 GDI 立即模式、无高 DPI 适配、
无 IME/对话框/剪贴板；事件缺 resize；**未在真实 Windows 机器上运行过**（本轮为交叉编译 +
导入表 + headless 运行的组合证据）；编译仍经 `zig cc`。

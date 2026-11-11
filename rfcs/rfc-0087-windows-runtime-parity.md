# RFC-0087: Windows 运行时补齐（把 Z 的能力搬到 Windows）

- 状态：**已实现（M3-79，2026-11-11）**
- 关联规范：§7 运行时 ABI、§7.4.2 交叉编译、§11 UI、§15.1 Windows
- 前置：RFC-0086（Windows 窗口程序）

## 1. 问题

RFC-0086 只让 Windows 能开窗口：运行时是「GUI + 内存 + 打印」子集，任何用到文件、线程、
channel、网络的 Z 程序交叉编译都会链接失败（实测 50 个语料里 9 个失败，缺 40+ 个符号）。

## 2. 实现（`runtime/zrt_win.c`）

| 模块 | Win32 实现 |
|---|---|
| 文件 I/O | `CreateFileA`/`ReadFile`/`WriteFile`/`GetFileAttributesExA`，返回码与 POSIX 版一致（`ZRT_ERR_FILE_*`） |
| 环境 / 时钟 | `getenv`；`QueryPerformanceCounter`（单调）、`GetSystemTimeAsFileTime`（墙上，含 1601→1970 偏移） |
| 原子量 | C11 `<stdatomic.h>`（i32/i64/bool 的 new/add/sub/load/store/xchg/cas） |
| mutex / condvar | `CRITICAL_SECTION` / `CONDITION_VARIABLE`（句柄池，`SleepConditionVariableCS`） |
| scope / spawn / detach / cancel | `CreateThread` + `__declspec(thread)` scope 栈 + `InterlockedExchange` 取消位；`scope_leave` 逐个 `WaitForSingleObject` |
| channel | 有界环 + 临界区 + 条件变量：阻塞 `send`/`recv`、`try_send`/`try_recv`、`close`、`len`/`capacity`、`select2` |
| 随机字节 | `BCryptGenRandom`（系统 CSPRNG，链接 `-lbcrypt`） |
| TCP 客户端 | **WinSock2**：`WSAStartup`/`getaddrinfo`/`connect`/`send`/`recv`/`closesocket`/`setsockopt`（链接 `-lws2_32`） |

## 3. 证据（`tests/winrt` → 4/4）

1. **59 个语料程序（`tests/cases/*.z` + `examples/*.z`）全部**交叉编译成 `x86_64-windows-gnu`；
2. GUI 程序导入 `USER32.dll`/`GDI32.dll` 且含 `CreateWindowExA`；
3. **TLS/HTTPS 客户端**（`examples/tls_probe.z`，内含完整 TLS 1.3 栈）导入 **`WS2_32.dll` + `bcrypt.dll`**；
4. 同一份源码在 Linux 上 e2e 仍 **50/50**（回归保护）。

对比：补齐前 41/50 语料可编译，缺 40+ 符号；补齐后 50/50（+9 个 examples）。

## 4. 限制（M4）

- **服务端**未移植：HTTP/WS 服务端、epoll 反应堆、线程池、X11、io_uring（Windows 需要 IOCP 后端）；
- 未在真实 Windows 机器上运行验证（证据为交叉编译 + 导入表 + Linux headless 回归）；
- channel 的 `select2` 用 1ms 轮询实现（POSIX 版用 10ms 切片），语义一致、延迟特性不同；
- 编译仍经 `zig cc`。

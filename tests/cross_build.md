# M3-21 跨目标构建矩阵（真实结果）

> 由 `bash tools/check_cross_build.sh --quick` 生成；本文件只记录构建结果，**不伪造**。
> 时间（UTC）：2026-11-09 01:38:00

## 环境

| 项 | 值 |
|---|---|
| Z 工具链 | z 0.1.0 (edition z2026, toolchain Zig 0.14.1) |
| C 编译器 | `zig cc`（Zig 0.14.1） |
| 目标 | x86_64-linux-musl x86_64-linux-gnu aarch64-linux-musl |
| 程序 | examples/hello.z |
| 运行 | 不交叉运行（无 qemu）；仅构建 + ELF 校验 |

## 结果

| target | 程序 | 状态 | e_machine | 链接 | file 输出 |
|---|---|---|---|---|---|
| `x86_64-linux-musl` | `examples/hello.z` | OK | x86-64 | static | `ELF 64-bit LSB executable, x86-64, version 1 (SYSV), statically linked, with debug_info, not stripped` |
| `x86_64-linux-gnu` | `examples/hello.z` | OK | x86-64 | dynamic | `ELF 64-bit LSB executable, x86-64, version 1 (SYSV), dynamically linked, interpreter /lib64/ld-linux-x86-64.so.2, for GNU/Linux 2.0.0, with debug_info, not stripped` |
| `aarch64-linux-musl` | `examples/hello.z` | OK | aarch64 | static | `ELF 64-bit LSB executable, ARM aarch64, version 1 (SYSV), statically linked, with debug_info, not stripped` |

## 结论

- **3/3 组合构建成功并通过 ELF 断言**（musl 静态；gnu 动态 libc，见 file 输出）。
- 限制：未在交叉产物上运行（需 qemu-user）；gnu 产物依赖宿主/目标 glibc。

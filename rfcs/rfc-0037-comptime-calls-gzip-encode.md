# RFC-0037: comptime 纯标量函数调用 + std.compress 编码（stored）

- 状态：**已实现（M3-20，2026-11-08）**
- 关联规范：§5.3（comptime 编译期计算/函数调用）、§14.1（std.compress 编码）
- 前置：RFC-0004（comptime 块）、RFC-0032（std.compress 解码）、RFC-0036（外层 const）

## 1. comptime 纯标量函数调用（checker）

- 扩展 RFC-0004 求值器：comptime 块内 `name(args...)`（callee 为直接 ident）解析到**非泛型、非
  extern、有 body** 的用户函数；泛型/方法/函数值/`module.name`/未定义 → E0512。
- 参数/返回类型必须为 comptime 标量 int/bool/char；实参个数/类型不匹配 → E0512。
- 每次调用新建 CtEnv scope 绑定参数（`mut` 可赋值）；函数体按求值器子集执行（字面量/算术/比较/
  逻辑/let/const/var/if/while/嵌套块/`return`/调用其它纯标量函数，递归允许）。
- **递归深度上限 64**，超限 → E0512「comptime call depth exceeded (limit 64)」；**共享 100_000 步
  预算**（递归/循环计入），超限 → E0511；无 comptime 结果缓存（重复调用重复求值，受预算约束）。
- 证据：checker **375**（+7：factorial(5)=120、fib(10)=55、嵌套 twice(add(1,2))=6、参数不匹配
  E0512、非纯函数 E0512、无限递归深度 E0512、200000 次循环预算 E0511）；e2e
  `tests/cases/comptime_calls.z`（fact5=120 / fib10=55 / nested=8）。
- 限制（M4）：仅直接 ident 调用非泛型用户函数（无方法/模块限定/函数值/泛型调用）；参数/返回限
  int/bool/char；函数体无 try/指针/聚合/字符串/数组/unsafe/for/match/defer/spawn；`return` 仅被调
  函数内；深度 64；预算共享；无结果缓存。

## 2. std.compress 编码（stored，stdlib）

- `compress_gzip_encode(src, dst, cap) -> CompressError!usize`：RFC1952 头（`1f 8b 08 00` + mtime=0
  + XFL=0 + OS=3）+ **stored deflate blocks（BTYPE=00，≤65535，LEN/NLEN）** + CRC32/ISIZE 尾；
  空输入 23B；cap 预检 → `error.output_too_small`；无堆分配。
- `compress_zlib_encode`：RFC1950 `0x78 0x01` + stored blocks + adler32(BE)；空输入 11B。
- 证据：`./z test std/compress.z` **14**（+5：gzip 往返/空输入 23B/70000B 多块/容量不足/zlib 往返）；
  stdlib_extra **78/78**（+4：gzip/zlib encode→decode 往返 + python `gzip.decompress`/
  `zlib.decompress` 独立校验，3 次稳定）。
- 限制（M4）：仅 stored（level 0，无压缩率，输出≈输入+每 65535B 块 5B 头+固定开销）；无 fixed/
  dynamic Huffman 编码/压缩级别/多 member/preset dictionary/可选头编码；mtime 固定 0（确定性）。

## 3. 门禁

- `zig build test` rc=0（1566）；run.sh **35/35 + 59/59**；专项 e2e 全绿（stdlib_extra 78、
  http 40×3、fastcgi 12、otlp 21、observability 18×3 等）；fmt **208 文件**；docs_check PASS；
  coverage gate PASS；code_size PASS；lint gate 43 文件 0 error/18 warning。

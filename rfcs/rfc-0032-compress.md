# RFC-0032: std.compress（DEFLATE/gzip/zlib 解码 + CRC32/Adler32）

- 状态：**已实现（M3-14，2026-11-08）**
- 关联规范：§14.1（标准库 compress，可选能力）、§10.2（HTTP 压缩解码基础）
- 前置：RFC-0014（标准库）、RFC-0011（HTTP）

## 1. 实现

- `std/compress.z`（新，纯 Z、无堆分配、无 import）：
  - `compress_crc32(data, init) -> u32`（IEEE 0xEDB88320，向量 `"123456789"`→0xCBF43926）；
    `compress_adler32(data, init)`（RFC1950）；
  - `compress_inflate(src, dst, dst_cap) -> CompressError!usize`：RFC1951 **stored / fixed Huffman /
    dynamic Huffman**；canonical Huffman 栈表 + 逐 bit 解码；length/distance base+extra 全表；
    输出写调用方缓冲 + 显式上限（防 zip 炸弹）；错误集
    `{truncated, bad_header, bad_block, bad_huffman, output_too_small}`；
  - `compress_zlib_decode`：CM=8/CINFO≤7/FCHECK%31=0/FDICT 拒绝 + adler32（BE trailer）校验；
  - `compress_gzip_decode`：magic/CM/FLG 保留位 + FEXTRA/FNAME/FCOMMENT/FHCRC + CRC32/ISIZE；
    多 member/尾随字节 → `error.bad_header`。
- 复杂度 O(输入+输出)；单线程安全。

## 2. 证据

- 自测 **9**（CRC/adler 向量；stored/fixed/dynamic 真实 zlib 字节；zlib；gzip 基本 +
  FEXTRA/FNAME/FCOMMENT/FHCRC；错误路径 bad_block/坏 zlib 头/截断/输出过小；多 member 拒绝）。
- e2e stdlib_extra **69/69**（+4：CRC32 3421780262、gzip decode "hello gzip world"、
  zlib decode "zlib hello data"、截断错误，3 次稳定）；`./z test std` 37；
  run.sh 31/57；fmt 198 文件；code_size PASS。

## 3. 限制（M4）

仅解码（无 encode/deflate 压缩）；无多 member、preset dictionary、流式/增量解压（整缓冲）；
尾随字节严格报错；Huffman 逐 bit（非查表加速）；未接 `Content-Encoding: gzip` 自动解码（HTTP M4）。

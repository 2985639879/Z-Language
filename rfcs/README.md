# RFC 流程（§20.1）

以下变更**必须**走 RFC：语法、类型系统、所有权模型、泛型、ABI、标准库公共 API、
`.zui` 语法与默认代码风格、块级 `try` 语法、安全检查消除 pass、并发原语、
包管理版本、语言 edition 变更。

模板：`rfc-XXXX-<slug>.md`，含背景、动机、语法/语义、兼容性、替代方案、
未决问题、实施计划、基准与回退。决议记录在 `rfcs/decisions/`。

## RFC 索引（截至 M2-27）

| RFC | 主题 | 状态 | 里程碑 |
|---|---|---|---|
| [0001](rfc-0001-semicolon-statements.md) | 语句以 `;` 终止 | 已接受（规范所有者要求） | M1.1 |
| [0002](rfc-0002-concrete-error-sets.md) | 具体错误集 | 已实现 | M2-1 |
| [0004](rfc-0004-generic-monomorphization.md) | 泛型完整单态化 | 已实现 | M2-2 |
| [0005](rfc-0005-generic-aggregates.md) | 泛型聚合与泛型方法 | 已实现 | M2-3 |
| [0006](rfc-0006-dyn-dispatch.md) | `dyn` 动态分发 | 已实现 | M2-5 |
| [0007](rfc-0007-explicit-type-args.md) | 显式类型实参 + 泛型方法 | 已实现 | M2-6 |
| [0008](rfc-0008-package-manager.md) | 包管理最小闭环（离线） | 已实现 | M2-8 |
| [0009](rfc-0009-structured-concurrency.md) | 结构化并发 v1 | 已实现 | M2-9a |
| [0010](rfc-0010-channels-backpressure.md) | 有界通道与背压 | 已实现 | M2-9b |
| [0011](rfc-0011-http-server.md) | HTTP/1.1 服务端 | 已实现 | M2-10 |
| [0012](rfc-0012-observability.md) | 可观测性（日志/指标/追踪） | 已实现 | M2-11（M2-21/26 增 OTLP） |
| [0013](rfc-0013-testing-framework.md) | 测试框架 | 已实现 | M2-12（M2-26 增快照） |
| [0014](rfc-0014-stdlib-expansion.md) | 标准库扩展 | 已实现 | M2-13（M2-27 增 UTF-8） |
| [0015](rfc-0015-comptime-value-params.md) | `comptime N: usize` 值参数 | 已实现 | M2-19 |
| [0016](rfc-0016-network-client.md) | 网络客户端 + OTLP 指标导出 | 已实现 | M2-21 |
| [0017](rfc-0017-registry-protocol.md) | 注册表协议 + ed25519 签名 | 已实现 | M2-23 |
| [0018](rfc-0018-websocket.md) | WebSocket 服务端（RFC 6455 子集） | 已实现 | M2-24 |
| [0019](rfc-0019-generic-interfaces.md) | 泛型 interface/impl/dyn | 已实现 | M2-25 |
| [0020](rfc-0020-protocol-tooling-polish.md) | TCP/FastCGI/快照/yank/OTLP traces | 已实现 | M2-26 |
| [0021](rfc-0021-utf8-c10k.md) | UTF-8 最小支持 + C10K 探针 | 已实现 | M2-27 |
| [0022](rfc-0022-stdlib-security-tooling.md) | 标准库补齐 + 工具链 + HTTP 语义层 | 已实现 | M3-1 |
| [0023](rfc-0023-async-http-and-language-polish.md) | epoll HTTP reactor + 裸指针/Send-Sync + 限流/Secrets/Lint | 已实现 | M3-2 |
| [0024](rfc-0024-testing-frontend-constraints.md) | fuzz/diff/fixture + std.frontend + 约束强制 + 配置格式化 + 非阻塞响应 | 已实现 | M3-3 |
| [0025](rfc-0025-coverage-alloc-baseline.md) | 覆盖率 + 分配门禁 + Zig 基线 + serialize/i18n + version commit | 已实现 | M3-4 |
| [0026](rfc-0026-ci-gates-edition-multireactor.md) | CI 门禁补齐（等价/双模式/注册表/Lint/高并发）+ edition + 多 reactor | 已实现 | M3-5 |
| [0027](rfc-0027-line-coverage-error-lint-stdlib.md) | 行级覆盖率 + §6.6 错误 Lint + SHA-1/Base64/URL/RFC3339 | 已实现 | M3-6 |
| [0028](rfc-0028-branch-coverage-otlp-logs-lint.md) | 分支覆盖率 + OTLP 日志/文件 sink + L0006 | 已实现 | M3-7 |
| [0029](rfc-0029-parallel-tests-router-platform.md) | 并行测试 + 哈希/前缀树路由 + 平台矩阵（按需 gap） | 已实现 | M3-8 |
| [0030](rfc-0030-on-demand-import-config.md) | 模块级按需引用裁剪 + std.config 配置加载 | 已实现 | M3-9 |
| [0031](rfc-0031-hashmap-self.md) | StrMap/I64Map 开放寻址哈希表 + `z self` | 已实现 | M3-10 |
| [0032](rfc-0032-compress.md) | std.compress（DEFLATE/gzip/zlib 解码 + CRC32） | 已实现（仅解码） | M3-14 |
| [0004](rfc-0004-comptime-blocks.md) | comptime 块表达式（标量求值 + 步数预算） | 已实现（标量子集） | M3-15 |
| [0033](rfc-0033-ws-client-coverage-gate.md) | WebSocket 客户端 + 覆盖率阈值门禁 | 已实现 | M3-16 |
| [0034](rfc-0034-http-gzip.md) | HTTP gzip 请求/响应解码集成 | 已实现（仅解码） | M3-17 |
| [0035](rfc-0035-fastcgi-mpx-doc-html-otel-labels.md) | FastCGI 多路复用 + z doc HTML + OTLP labels/采样 | 已实现 | M3-18 |
| [0036](rfc-0036-comptime-outer-const-payload-ext-refcount.md) | comptime 外层 const + payload f64/char + std.refcount | 已实现（shared 语言语义 M4） | M3-19 |
| [0037](rfc-0037-comptime-calls-gzip-encode.md) | comptime 纯标量函数调用 + gzip 编码 | 已实现（stored 编码） | M3-20 |
| [0038](rfc-0038-cross-build-fixed-huffman.md) | 跨目标构建矩阵 + fixed-Huffman 编码 | 已实现（无交叉运行） | M3-21 |
| [0039](rfc-0039-comptime-arrays.md) | comptime 整数数组/编译期查找表 | 已实现（整数数组子集） | M3-22 |
| [0040](rfc-0040-build-timing-profile.md) | 构建阶段计时（--timing / z profile） | 已实现 | M3-23 |
| [0041](rfc-0041-csrf-template.md) | CSRF 防护 + 自动转义 HTML 模板 | 已实现（无控制流模板） | M3-24 |
| [0042](rfc-0042-context-escaping-secure-zero.md) | 上下文感知转义 + secure_zero + L0011 | 已实现（显式过滤器） | M3-25 |
| [0043](rfc-0043-metrics-multilabel-repl.md) | metrics 多 label 集合 + z repl | 已实现 | M3-26 |
| [0044](rfc-0044-pkg-vuln-db.md) | z pkg audit 离线漏洞库 | 已实现（本地库） | M3-27 |
| [0045](rfc-0045-aggregate-payload-auto-context.md) | 聚合错误 payload + 模板自动上下文推断 | 已实现（≤16B flat） | M3-28 |
| [0046](rfc-0046-http2-h2c.md) | HTTP/2 h2c 最小服务端 + 客户端 | 已实现（最小子集） | M3-29 |
| [0047](rfc-0047-http2-hpack-full.md) | HTTP/2 HPACK Huffman/动态表 + CONTINUATION + 流控 | 已实现（解码完整） | M3-30 |
| [0048](rfc-0048-ui-runtime-headless.md) | headless UI 运行时 + std.gui + .zui 构建器 | 已实现（headless） | M3-31 |
| [0049](rfc-0049-exemplars-registry-auth.md) | histogram exemplars + 注册表私有认证 | 已实现（静态 Bearer） | M3-32 |
| [0050](rfc-0050-comptime-reflection.md) | comptime 反射原语 + 类型布局 | 已实现（comptime 块内） | M3-33 |
| [0051](rfc-0051-x11-backend.md) | UI X11 真窗口后端 + python mock e2e | 已实现（协议级） | M3-34 |
| [0052](rfc-0052-shared-send-sync.md) | 语言级 shared + Send/Sync 深化 | 已实现（字段递归） | M3-35 |
| [0053](rfc-0053-reflection-names.md) | comptime 反射遍历 + comptime str | 已实现 | M3-36 |
| [0054](rfc-0054-std-mock.md) | std.mock 显式 mock 框架 | 已实现（显式注册） | M3-37 |
| [0055](rfc-0055-remote-dynamic-sampling.md) | 远程动态采样配置 | 已实现（静态令牌） | M3-38 |
| [0056](rfc-0056-comptime-codegen-tables.md) | comptime 编译期数据/代码生成 | 已实现（整数表） | M3-39 |
| [0057](rfc-0057-hkdf-tls13-keyschedule.md) | HKDF + TLS 1.3 密钥调度基础 | 已实现（地基；TLS 端到端 M4） | M3-40 |
| [0058](rfc-0058-tls-aead-chacha20.md) | ChaCha20-Poly1305 AEAD | 已实现（RFC 8439 向量） | M3-41 |
| [0059](rfc-0059-tls-aes-gcm.md) | AES-128-GCM | 已实现（FIPS-197 + GCM 向量） | M3-42 |
| [0060](rfc-0060-x25519.md) | X25519 密钥交换 | 已实现（RFC 7748 向量） | M3-43 |
| [0061](rfc-0061-tls13-record-keyschedule.md) | TLS 1.3 记录层 + 密钥调度 | 已实现（握手层 M4） | M3-44 |
| [0062](rfc-0062-x509-keyupdate.md) | X.509 DER 解析 + KeyUpdate | 已实现（无密码学验证） | M3-45 |
| [0063](rfc-0063-tls13-client-main-exit.md) | TLS 1.3 客户端握手 + main 退出码 | 已实现（openssl 互操作） | M3-48 |
| [0064](rfc-0064-tls13-cert-checks.md) | 证书主机名/有效期检查 + 严格模式 | 已实现（无签名校验） | M3-49 |
| [0065](rfc-0065-tls13-alpn.md) | TLS 1.3 ALPN 协商 | 已实现（http/1.1） | M3-50 |
| [0066](rfc-0066-x509-signature-ranges.md) | X.509 签名/TBS/SPKI 字节范围 | 已实现 | M3-51 |
| [0067](rfc-0067-p256-ecdsa-verify.md) | P-256 ECDSA 验签 + CertificateVerify | 已实现 | M3-52 |
| [0068](rfc-0068-x509-chain-trust-anchor.md) | 信任锚链验证 + tls13_connect_trusted | 已实现 | M3-53 |
| [0069](rfc-0069-chain-building-pem.md) | 多级链构建 + PEM 信任锚 | 已实现 | M3-54 |
| [0070](rfc-0070-path-constraints-system-ca.md) | 路径约束 + 系统 CA bundle | 已实现 | M3-55 |
| [0071](rfc-0071-rsa-pkcs1-verify.md) | RSA 验签（PKCS#1 v1.5） | 已实现 | M3-56 |
| [0072](rfc-0072-rsa-pss.md) | RSA-PSS 验签原语 | 已实现 | M3-57 |
| [0073](rfc-0073-tls-rsa-certverify.md) | TLS 1.3 RSA CertificateVerify | 已实现（全 RSA 路径） | M3-58 |
| [0074](rfc-0074-eku-server-auth.md) | 叶证书 EKU/serverAuth | 已实现 | M3-59 |
| [0075](rfc-0075-keyupdate.md) | TLS 1.3 KeyUpdate 收发 | 已实现 | M3-60 |
| [0076](rfc-0076-https-client.md) | HTTPS 客户端（http_client.https_get*） | 已实现（仅 HTTP/1.1） | M3-61 |
| [0077](rfc-0077-crl-revocation.md) | CRL 解析与离线吊销检查 | 已实现（已入 CI） | M3-62 |
| [0078](rfc-0078-name-constraints.md) | NameConstraints（dNSName） | 已实现 | M3-64 |
| [0079](rfc-0079-p384-sha384.md) | P-384 + SHA-384 验签 | 已实现 | M3-65 |
| [0080](rfc-0080-all-sans-constrained.md) | NameConstraints 全部 SAN | 已实现 | M3-66 |
| [0081](rfc-0081-close-notify-connection-api.md) | close_notify + 连接 API | 已实现 | M3-67 |
| [0082](rfc-0082-tls-probe-example.md) | TLS 探测示例 | 已实现 | M3-68 |
| [0083](rfc-0083-field-type-reflection.md) | 字段类型反射 | 已实现 | M3-69 |
| [0084](rfc-0084-lsp-server.md) | `z lsp` LSP 服务端 | 已实现（LSP 子集） | M3-70b |
| [0085](rfc-0085-self-hosting.md) | 编译器自举路线（阶段 A + B1 完成） | 已接受；A、B1 已实现 | M3-76 |
| [0086](rfc-0086-windows-gui.md) | Z 语言支持 Windows 窗口程序 | 已实现（交叉编译 + 导入表验证） | M3-76 |
| [0087](rfc-0087-windows-runtime-parity.md) | Windows 运行时补齐（文件/线程/channel/网络） | 已实现 | M3-77 |
| [0088](rfc-0088-windows-server.md) | Windows 服务端（HTTP/1.1 + WebSocket） | 已实现 | M3-79 |
| [0089](rfc-0089-stage2-selfhosting.md) | 阶段 2 自举（词法/语法/检查/驱动换成 Z）的计划与门禁 | 已接受（计划；阶段 2 未开始） | 计划中 |
| [0090](rfc-0090-selfhost-fnptr.md) | 自举后端的函数值最小切片（`fn (…) -> T`）施工图：零 ctx 布局改动的 7 步、必守拒绝清单与门禁 | 已接受（方案已定；实现待进行） | 计划中 |
| [0091](rfc-0091-selfhost-arena.md) | 自举后端的 `std.mem.Arena` 切片：24 字节头 + 一格句柄 + 5 个方法的固定面投影，把 `stdlib_api.z` 翻过来 | 已接受（方案已定；实现待进行） | 计划中 |
| [0003](rfc-0003-error-payload.md) | 错误 payload | 已实现（M3-11，标量 ABI） | M3-11 |

> 历史决议：docs/compliance-report.md §2–§5、docs/m1-report.md 附录；每个 RFC 文末有实现记录。

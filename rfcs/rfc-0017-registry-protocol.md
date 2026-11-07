# RFC-0017: 注册表最小协议与 ed25519 签名（§13.3）

- 状态：**已实现（M2-23，2026-11-06）**
- 关联规范：§13.3.1（SemVer/发布）、§13.3.2（命名空间/注册表）、§13.3.4（yank/弃用）、
  §13.3.6（供应链安全：签名/漏洞扫描）、§13.4（edition）
- 前置：RFC-0008（离线包管理）、RFC-0016（网络客户端）

## 目标（M2-23 最小闭环，明文 HTTP）

1. **注册表 HTTP/JSON 协议**（扁平包，无嵌套 registry 依赖）：
   - `PUT /packages/<name>/<version>`（`Authorization: Bearer TOKEN`）上传包文档；
   - `GET /packages/<name>/<version>` 下载；`GET /index/<name>` 版本索引；
2. **发布** `z pkg publish --registry URL --token T [--key FILE]`：
   包文档 `{name, version, edition, manifest, files:[{path, sha256, content_b64}], dependencies,
   signature?, pubkey?}`（files = `z.pkg` + `src/**`，路径安全校验）；
3. **拉取** `z pkg add --registry URL <name>[@ver] [--version req] [--token T] [--trust-key HEX]`：
   index → 按 SemVer 选最高满足版本 → 包文档 → 逐文件 sha256 校验 →（可选）签名验证 →
   解包到缓存 → 写清单（`registry`/`resolved`/`[trust] keys`）与 `z.lock`
   （`source=registry+URL`、树哈希、`signature_status`/`pubkey`）；`update` 对 registry 依赖重解析；
4. **签名**：`z pkg keygen [--out DIR]`（ed25519 seed 0600 + `.pub` hex）；publish `--key` 对
   **规范化摘要**签名：`SHA-256("z-pkg-v1\0" name "\0" version "\0" edition "\0"
   (排序文件 path "\0" sha256hex "\n")*)`；信任策略：`z.pkg [trust] keys` 或 `--trust-key`；
   配置信任后 unsigned/不受信 key/坏签名一律拒绝；
5. **安全边界**：10s 超时、响应/单文件/包载荷 ≤16MiB、文件数 ≤4096、拒绝 `..`/绝对路径/
   反斜杠/重复路径；http only（https 明确报 TLS 未实现）。

**M2-23 不做（M3/M4）**：TLS（https）、yank/deprecate、重定向/重试/代理、除 Bearer 外认证、
私有注册表、完整 OCI 风格分层、在线漏洞库、缓存 GC、嵌套 registry 依赖。

## 锁文件扩展

```json
{"name":"mylib","version":"0.2.0","source":"registry+http://127.0.0.1:8085",
 "sha256":"…","constraint":"^0.2.0","signature_status":"verified","pubkey":"…","dependencies":[]}
```

- 确定性：排序、无时间戳；`verify` 离线重算 cache 树哈希并重验签名；`sbom` 组件含
  `z:signature_status`/`z:pubkey`；`audit` 显示签名状态；`dependencyRoots` 返回 cache 根供跨包 import。

## 缓存

`$Z_PKG_CACHE`（默认 `$HOME/.cache/z/pkg`）`/<sha256(registry)[0..12]>/<name>-<version>/`；
解包 `z.pkg`+`src/**` + `.z-registry.json` 元数据（不参与树哈希）；临时目录 + rename 原子安装。

## 测试与门禁

- `pkg.zig` 26 项（新增 4 registry：进程内 TCP stub 覆盖 publish/index/doc、tamper hash、坏签名、
  unsigned+trust 拒绝、404、路径穿越、150ms 超时、keygen 0600、`[trust]` 解析）。
- e2e `tests/registry/run.sh` **16/16**（python stub）：signed publish → add（lock verified）→
  `z build` 跨包 import → run 7/42 ×3 稳定；错误 token/篡改内容/404/篡改签名拒绝；SIGTERM。
- 回归：`zig build test` rc=0、`tests/run.sh` 28/28+47/47、`tests/pkg_run.sh` 14/14 离线不受影响、
  fmt canonical；CI loopback step。

## 限制

- 仅扁平 registry 包（包文档声明 dependencies 被拒绝，M3）；token 经 argv 可见；
- 无 TLS/重定向/重试/代理；yank/deprecate/漏洞扫描/私有认证 M3；
- `publish --dry-run` 哈希仅覆盖可发布集合（与锁全树哈希含义不同，文档注明）。

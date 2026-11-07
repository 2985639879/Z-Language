# 包管理（`z pkg`，M2-26）

> 规范依据：§13（库生态、包管理与版本演进）、§7（Zig 引用 A/B 级）、§19.2 门禁 17。
> 设计：[RFC-0008](../rfcs/rfc-0008-package-manager.md)（离线最小闭环）、[RFC-0017](../rfcs/rfc-0017-registry-protocol.md)（注册表协议 + ed25519 签名）、[RFC-0020](../rfcs/rfc-0020-protocol-tooling-polish.md)（yank/deprecate）。
> **运行时能力**：离线命令始终可用；`--registry` 命令走明文 HTTP（TLS 未实现，M3）。

## 1. 清单 `z.pkg`

```toml
[package]
name = "app"
version = "0.1.0"
edition = "z2026"
description = "demo app"
license = "MIT"

[dependencies]
mylib = { path = "../mylib", version = "^0.1.0" }

[zig-dependencies]
# A 级（编译期静态集成）默认；B 级必须显式 level = "B" + reason（§7.1/§13.2）
somezig = { url = "https://example.invalid/somezig.tar.gz", hash = "sha256-…", level = "A", reason = "…" }

[compiler]
monomorph_budget = 256
```

- TOML 子集：表头、字符串、整数、内联表 `{ k = v }`、注释。
- 版本约束：精确 `1.2.3`、`^1.2.3`（兼容）、`~1.2.3`（补丁级）。
- 包名 `[a-z][a-z0-9-]*`；版本必须 SemVer 2.0；`edition` 必须已知。

## 2. 锁文件 `z.lock`

```json
{
  "lock_version": 1,
  "generator": "z 0.1.0",
  "packages": [
    {
      "name": "mylib",
      "version": "0.1.0",
      "source": "path+../mylib",
      "sha256": "…64 hex…",
      "constraint": "^0.1.0",
      "dependencies": []
    }
  ]
}
```

- 确定性：包按 name 排序、无时间戳/机器路径（可复现，§P2-9）；`sha256` 是依赖目录树哈希
  （相对路径排序 + 内容，排除 `.git/zig-out/.zig-cache/build/z.lock`）。
- 传递依赖全部写入锁文件（§13.3.5）；环检测 + 深度上限 64。
- **锁文件必须提交**；`z pkg verify` 在 CI 校验清单↔锁↔内容一致。

## 3. 命令

```bash
z pkg add ../mylib            # 添加路径依赖并重算锁
z pkg remove mylib            # 移除并重算锁
z pkg update                  # 重新解析依赖、更新锁（内容哈希变化可见）
z pkg list                    # 依赖树（名称/版本/来源/哈希前缀）
z pkg verify                  # CI 门禁：清单↔锁↔哈希；不一致 exit 1
z pkg audit                   # verify + 供应链报告；离线无漏洞库（明确提示）
z pkg sbom -o sbom.json       # CycloneDX-lite SBOM（组件+哈希）
z pkg publish --dry-run       # 校验可发布性并打印内容哈希（不联网）
z pkg yank <name> <ver>       # 需要注册表 → 离线错误 exit 2
z pkg deprecate <name> <ver>  # 同上
```

## 4. 跨包 import

```z
module main;

import std.io;
import mylib.util;      // <dep root>/src/util.z
import mylib.math.add;  // <dep root>/src/math/add.z

fn main() -> !void {
    io.print_int(mylib.util.twice(21) + mylib.math.add.add(1, 2));
    io.newline();
}
```

- `import <pkg>.<module>;` 从依赖包 `src/` 解析；`import <pkg>;` 解析 `src/main.z`，
  不存在则 `src/<pkg>.z`。
- 模块名即完整导入名（如 `mylib.util`），与 std 模块同等多包合并；未 import 的依赖不编译（§7.4）。
- 依赖缺失/锁不一致/哈希不匹配 → 编译错误并提示 `z pkg update` / `z pkg verify`。

## 4.1 注册表协议（M2-23，RFC-0017）

- **传输**：明文 HTTP/JSON（`https://` 直接报 TLS 未实现，exit 1）。
- **端点**：
  - `PUT /packages/<name>/<version>`（`Authorization: Bearer <token>`）上传包文档；
  - `GET /packages/<name>/<version>` 下载包文档；
  - `GET /index/<name>` 版本索引；
  - `POST /packages/<name>/<version>/yank`（Bearer，`{"yanked":true|false}`）；
  - `POST /packages/<name>/<version>/deprecate`（Bearer，`{"message":"..."}`）。
- **包文档**：`{name, version, edition, manifest, files:[{path, sha256, content_b64}], dependencies,
  signature?, pubkey?}`（files = `z.pkg` + `src/**`；路径安全校验）。
- **命令**：
  - `z pkg publish --registry URL --token T [--key FILE]`：0 成功；1 网络/状态码/校验/签名错误；
    2 缺参数。不带 `--registry` 时 `publish` 仍为离线（exit 2），`publish --dry-run` 保留；
  - `z pkg add --registry URL <name>[@ver] [--version req] [--token T] [--trust-key HEX]`；
  - `z pkg update [--token T] [--trust-key HEX]`（registry 依赖重解析）；
  - `z pkg keygen [--out DIR]`（ed25519 seed 0600 + `.pub` hex）；
  - `z pkg yank --registry URL --token T <name>[@ver] [--undo]`；
  - `z pkg deprecate --registry URL --token T <name>[@ver] --message TEXT`。
- **签名**：ed25519；规范化摘要 = `SHA-256("z-pkg-v1\0" name \0 version \0 edition \0 +
  排序文件(path\0sha256_hex\n)*)`；信任来源 `z.pkg [trust] keys = ["hex",...]` 或 `--trust-key`
  （持久化进清单）；配置信任后 unsigned/不受信 key/坏签名一律拒绝。
- **yank/deprecate**：`add/update` **永不选择 yanked**（显式精确命中 → 拒绝）；deprecated 可用，
  `list/audit` 输出 warning；yank 仅影响新解析（已安装副本仍可 build，`update` 迁移）。
- **缓存**：`$Z_PKG_CACHE`（默认 `$HOME/.cache/z/pkg`）`/<sha256(registry)[0..12]>/<name>-<version>/`；
  解包 `z.pkg`+`src/**` + `.z-registry.json`（元数据不参与树哈希），临时目录+rename 原子安装。
- **锁扩展**：registry 依赖 `source = "registry+http://host:port"`，另含 `signature_status`/`pubkey`；
  仍排序、无时间戳、确定性；`verify` 离线重算 cache 树哈希并重验签名。
- **安全边界**：10s 超时、响应/单文件/包载荷 ≤16MiB、文件数 ≤4096、拒绝 `..`/绝对路径/反斜杠/
  重复路径；无重定向/重试/代理。

## 5. CI 用法

```yaml
- run: z pkg verify          # 锁文件一致性（§19.2 门禁 17）
- run: bash tests/pkg_run.sh      # 离线端到端：add/verify/audit/sbom/publish-dry-run/跨包构建
- run: bash tests/registry/run.sh # 注册表 e2e（loopback）：publish/add/签名/yank/deprecate/篡改拒绝
```

## 6. 诚实边界（M3 才做）

| 能力 | 状态 |
|---|---|
| 路径依赖、版本约束、锁文件、树哈希、SBOM、publish --dry-run | ✅ M2-8 |
| 跨包 import 编译 | ✅ M2-8 |
| 注册表 HTTP/JSON 协议（publish/add/update/index/doc） | ✅ M2-23（明文 HTTP） |
| ed25519 keygen/签名/信任验证、cache、锁/SBOM 签名状态 | ✅ M2-23 |
| yank/deprecate（协议 + 命令 + 解析策略 + 警告） | ✅ M2-26 |
| TLS/https、重定向/重试/代理、除 Bearer 外认证、私有注册表 | ⛔ M3 |
| 密钥托管/Hardware token、在线漏洞库扫描 | ⛔ M3 |
| `[zig-dependencies]` 的 URL 下载/校验（当前仅记账 + A/B 标注） | ⛔ M3 |
| 完整 TOML（数组/多行字符串）、per-module 预算、undeprecate/allow-yanked | ⛔ M3 |

> 离线环境下 `audit` 会明确输出"未配置漏洞数据库"，这**不是**"无漏洞"的证明；
> `publish/yank/deprecate` 在缺少 `--registry` 时返回用法错误（exit 2），不伪装成功（§23.1）。

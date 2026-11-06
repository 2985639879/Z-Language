# 包管理（`z pkg`，M2-8 最小闭环）

> 规范依据：§13（库生态、包管理与版本演进）、§7（Zig 引用 A/B 级）、§19.2 门禁 17。
> 设计：[RFC-0008](../rfcs/rfc-0008-package-manager.md)。**当前严格离线**：无注册表网络协议。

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

## 5. CI 用法

```yaml
- run: z pkg verify          # 锁文件一致性（§19.2 门禁 17）
- run: bash tests/pkg_run.sh # 端到端：add/verify/audit/sbom/publish-dry-run/跨包构建
```

## 6. 诚实边界（M3 才做）

| 能力 | 状态 |
|---|---|
| 路径依赖、版本约束、锁文件、树哈希、SBOM、publish --dry-run | ✅ M2-8 |
| 跨包 import 编译 | ✅ M2-8 |
| 注册表网络协议、真实 publish/yank/deprecate、私有注册表 | ⛔ M3 |
| 签名密钥托管（ed25519 签名流程）、在线漏洞库扫描 | ⛔ M3 |
| `[zig-dependencies]` 的 URL 下载/校验（当前仅记账 + A/B 标注） | ⛔ M3 |
| 完整 TOML（数组/多行字符串）、per-module 预算 | ⛔ M3 |

> 离线环境下 `audit` 会明确输出"未配置漏洞数据库"，这**不是**"无漏洞"的证明；
> `publish/yank/deprecate` 直接返回 offline 错误，不伪装成功（§23.1）。

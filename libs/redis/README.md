# z-redis

`z-redis` 是一个零 C 客户端依赖的 Redis 客户端：Z 源码直接通过 `std.net.TcpStream` 发送 RESP2 帧。它不使用 hiredis，也不需要系统 Redis 库。

## 功能

- RESP2 命令编码：数组 + binary-safe bulk string（键和值可包含 NUL、CR/LF）。
- RESP2 回复解码：simple string、error、i64 integer、bulk string、null、嵌套 array。
- 增量帧检测：TCP 短读时继续接收，非法整数、错误终止符和尾随数据会报 `error.protocol`。
- 阻塞客户端：connect/auth/set/get/del/exists/incr/expire/close，以及任意命令 `command`。
- 单回复与单帧上限 16 MiB，参数数/数组元素数上限 65536，嵌套深度上限 64。

## 引入

在应用的 `z.pkg` 中使用路径依赖（`redis` 是本地导入别名）：

```toml
[dependencies]
redis = { path = "../libs/redis", version = "^0.1.0" }
```

运行 `z pkg update` 后：

```z
import redis.redis;
```

当前 Z 编译器不支持 `Type.staticMethod()` 调用语法，因此构造客户端使用模块级 `redis.connect`；`Client.connect` 声明也保留用于 API 形状兼容。

## 示例

```z
#![unsafe]
module main;

import redis.redis;

fn main() -> !void {
    var client = try redis.connect("127.0.0.1", 6379);
    defer client.close();

    // 仅在服务器设置密码时调用：
    // try client.auth("secret");
    try client.set("hello", "world");
    if (try client.get("hello")) |value| {
        // value 在下一次命令前有效。
    }
    let existed = try client.exists("hello");
    let expiry_set = try client.expire("hello", 60);
    let removed = try client.del("hello");
    return;
}
```

完整示例位于 `examples/basic.z`。构建：

```bash
./z build libs/redis/examples/basic.z -o /tmp/redis_basic
/tmp/redis_basic
```

示例连接 `127.0.0.1:6379`；如果环境变量 `REDIS_PASSWORD` 存在，会先执行 AUTH。没有运行 Redis 时构建仍然成功，执行会打印连接失败。

## API

```z
pub fn connect(host: str, port: u16) -> RespError!Client;

pub struct Client {
    pub fn connect(host: str, port: u16) -> !Client; // 见上方编译器限制
    pub fn command(self: &mut Client, args: []str) -> RespError!Value;
    pub fn auth(self: &mut Client, password: str) -> !void;
    pub fn set(self: &mut Client, key: str, value: str) -> !void;
    pub fn get(self: &mut Client, key: str) -> !?str;
    pub fn del(self: &mut Client, key: str) -> !i64;
    pub fn exists(self: &mut Client, key: str) -> !bool;
    pub fn incr(self: &mut Client, key: str) -> !i64;
    pub fn expire(self: &mut Client, key: str, seconds: i64) -> !bool;
    pub fn error_message(self: &Client) -> str;
    pub fn close(self: &mut Client) -> void;
}
```

- `get` 不存在时返回 `null`；返回的字符串借用客户端接收缓冲区，**下一次命令或 close 后失效**。
- `command` 可执行其它 Redis 命令。若返回数组，使用 `value.array_len()` / `value.at(i)` 访问，并调用 `value.deinit()` 释放数组存储。`at` 返回浅视图，不要单独释放其子数组。
- Redis `-ERR ...` 映射为 `error.server`，可用 `client.error_message()` 读取消息（同样在下一次命令前有效）。
- `close` 幂等。客户端按单线程、一次一个命令设计；不支持并发调用、流水线、订阅、RESP3、TLS、Unix socket 或自动重连。
- 网络超时由 `std.net` 当前实现统一映射为 `error.io`。

### 纯协议 API

```z
pub fn resp_encoded_len(args: []str) -> RespError!usize;
pub fn resp_encode(args: []str, out: *mut u8, cap: usize) -> RespError!usize;
pub fn resp_frame_len(input: str) -> RespError!usize;
pub fn resp_decode(input: str) -> RespError!Value;
```

`resp_frame_len` 对短帧返回 `error.incomplete`；`resp_decode` 要求输入恰好是一个完整回复。字符串值借用输入缓冲区，数组堆存储由 `Value.deinit` 释放。

## 测试

```bash
./libs/redis/tests/run.sh
```

测试全部使用内存数据，不需要 Redis 服务，覆盖 SET/二进制编码、所有 RESP2 标量、嵌套/空值数组、逐字节短帧、非法整数、整数溢出、错误 bulk 终止符和尾随数据。

当前未附带真实 Redis 集成测试；`examples/basic.z` 可作为手工集成冒烟测试。

## 协议说明

命令：

```text
*<argc>\r\n
$<len>\r\n<arg bytes>\r\n
...
```

回复首字节：`+` simple string、`-` error、`:` integer、`$` bulk string、`*` array。bulk 的长度按字节计，所以内容不需要转义。null bulk/null array 分别使用 `$-1\r\n` 和 `*-1\r\n`。

## License

MIT，见 `LICENSE`。

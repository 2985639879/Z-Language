# z-mysql

纯 Z 的 MySQL 原生协议客户端：直接使用 `std.net` 的阻塞 TCP，不链接
`libmysqlclient` 或其他 C 客户端库。当前实现协议 10、`mysql_native_password`、
`COM_QUERY`、`COM_QUIT` 和经典文本结果集。

## 结构

```text
libs/mysql/
  z.pkg
  src/mysql.z          # TCP、握手/认证、命令与流式结果集
  src/protocol.z       # 可独立使用的协议编码/解码原语
  examples/basic.z
  tests/mysql_test.z
  tests/run.sh          # 在临时消费方包中运行测试
  README.md
  LICENSE
```

## API

```z
import mysql.mysql;

var conn = try mysql.mysql_connect("127.0.0.1", 3306, "user", "password", "db");
defer conn.close();

var rows = try conn.query("SELECT id, name FROM users");
while (try rows.next()) {
    let id = rows.columnInt(0);
    let name = rows.columnText(1);
}
rows.close();

let affected = try conn.exec("UPDATE users SET active = 1");
```

也提供静态形式 `Conn.connect(host, port, user, password, db)`。`ResultSet` 的
`columnText` 是借用视图，仅在下一次 `next()`/`close()` 前有效；SQL NULL、越界列或
非法文本数字分别返回空串/0。`affectedRows()` 和 `columnCount()` 可查询元数据。
一个连接同时只能有一个未完成结果集；新查询前必须耗尽或关闭旧结果集。

## 协议要点

- 4 字节包头：3 字节小端 payload 长度 + 1 字节序列号，并校验序列号。
- 解析协议 10 握手、能力标志、字符集和两段 salt。
- `SHA1(password) XOR SHA1(salt + SHA1(SHA1(password)))`；支持 AuthSwitch 请求。
- 长度编码整数/字符串、OK/ERR、ColumnDefinition41、EOF 和文本行。
- 结果集逐包读取，不在内存中累积全部行。

## 验证

```bash
export PATH=/home/ZLanguage/.toolchain/bin:$PATH
./z check libs/mysql/src/mysql.z
./z check libs/mysql/src/protocol.z
./z fmt --check libs/mysql/src/mysql.z
./z fmt --check libs/mysql/src/protocol.z
bash libs/mysql/tests/run.sh
```

测试脚本默认使用 `zig-out/bin/z`，可通过 `Z_BIN=/path/to/z` 覆盖。它在临时目录
建立本地依赖包，避免修改仓库锁文件，也不需要 MySQL 服务或网络。

## 当前限制

- 仅 `mysql_native_password`；`caching_sha2_password` 明确返回 `unsupported_auth`。
- 无 TLS、预处理语句、二进制协议、多语句/多结果集和异步 I/O。
- 不支持超过 16 MiB 的连续包重组；单包上限为协议规定的 16,777,215 字节。
- 连接默认 5 秒收发超时；只实现经典 EOF 结果集，不启用 `CLIENT_DEPRECATE_EOF`。
- 示例中的服务器、账号和 SQL 需按实际环境修改；单元测试不执行真实服务器集成。

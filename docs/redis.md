# Local Redis prototype / 로컬 Redis 프로토타입

Use the separate [key-value example](../examples/integration/redis.zig) with Redis 8.12.2 and Zig 0.17.1. The script starts a disposable server with a private Unix socket, no TCP listener and no persistence. Set REDIS_SERVER to the executable path if needed.

```sh
zig build redis-example -Dsqlite=false
sh examples/check-redis.sh
```

Each SET, GET or DEL opens its own socket. Keep the socket path alive for the client lifetime. GET writes into your buffer and distinguishes missing keys from empty values. Authentication, remote connections and pooling are outside this prototype.

Use `try client.setWith(key, value, .{ .condition = .if_absent, .expiry = .{ .milliseconds = 60000 } })` to create a key with a 60-second expiry in one SET. A failed condition returns false without changing the value or expiry. For an existing key use `.if_present` and `.expiry = .keep` to retain its deadline. Plain set clears the expiry. `try client.ttl(key)` distinguishes missing, persistent and remaining milliseconds.

Use `try client.getMany(&keys, &values, &storage)` for one MGET round trip. Supply one `?[]const u8` slot per key and enough bytes for all values, including duplicates. Results follow key order and borrow storage. Missing keys and non-string values yield null. Empty strings remain present. Discard both buffers on error. An empty key list makes no request.

For one atomic batch, pass a nonempty slice of `orm.Redis.Entry` to `try client.setMany(entries, .if_absent)`. MSETNX returns false and writes nothing if any key exists. Use `.always` for unconditional MSET. Successful writes replace values and clear previous deadlines. Neither mode sets a new expiry.

## 한국어

[키값 예제](../examples/integration/redis.zig)는 Redis 8.12.2와 Zig 0.17.1에서 검증했습니다. 스크립트는 TCP와 영구 저장을 끈 임시 서버를 전용 유닉스 소켓으로 실행합니다. 필요하면 REDIS_SERVER에 실행 파일 경로를 지정하세요.

```sh
zig build redis-example -Dsqlite=false
sh examples/check-redis.sh
```

SET, GET, DEL마다 소켓을 새로 엽니다. 클라이언트를 사용하는 동안 소켓 경로 문자열을 유지하세요. GET은 전달한 버퍼에 결과를 쓰고 키가 없는 경우와 빈 값을 구분합니다. 인증, 원격 연결, 연결 풀은 아직 지원하지 않습니다.

`try client.setWith(key, value, .{ .condition = .if_absent, .expiry = .{ .milliseconds = 60000 } })`은 키가 없을 때만 60초 만료와 함께 한 번에 저장합니다. 조건이 맞지 않으면 값과 만료 시각을 유지하고 false를 반환합니다. 기존 키의 만료 시각을 유지하며 갱신하려면 `.if_present`와 `.expiry = .keep`을 사용하세요. 기본 set은 만료를 해제합니다. `try client.ttl(key)`로 키 없음, 만료 없음, 남은 밀리초를 구분합니다.

`try client.getMany(&keys, &values, &storage)`로 여러 키를 한 번의 MGET 요청으로 조회합니다. 키마다 `?[]const u8` 슬롯 하나와 중복 값을 포함한 전체 바이트를 담을 버퍼를 준비하세요. 결과는 입력 순서대로 저장되며 storage를 참조합니다. 키가 없거나 문자열이 아니면 null이고 빈 문자열은 유지됩니다. 오류 시 두 버퍼의 결과를 버리세요. 빈 키 목록은 요청을 보내지 않습니다.

`try client.setMany(entries, .if_absent)`에 비어 있지 않은 `orm.Redis.Entry` 슬라이스를 전달하면 MSETNX로 한 번에 저장합니다. 하나라도 이미 존재하면 아무 키도 변경하지 않고 false를 반환합니다. 조건 없이 덮어쓰려면 `.always`를 사용하세요. 저장에 성공하면 기존 만료 시각이 해제되며 새 만료 시각은 지정하지 않습니다.

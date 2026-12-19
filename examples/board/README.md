# Users and posts on localhost

Zig handles typed SQLite writes, lookups and deletes. Python 3 uses its standard HTTP server to launch one Zig process per request. From the repository root on macOS or Linux:

```sh
zig build board
python3 examples/board/server.py --test
python3 examples/board/server.py
```

In a second terminal:

```sh
curl -X PUT -d '{"value":"Ada"}' http://127.0.0.1:8090/users/1
curl -X PUT -d '{"value":"First post"}' http://127.0.0.1:8090/posts/1
curl http://127.0.0.1:8090/posts/1
curl -X DELETE http://127.0.0.1:8090/posts/1
```

Use a positive integer ID. PUT creates or replaces a value. GET returns JSON or 404. DELETE returns 204 or 404. The standalone demo stores disposable data in `zig-out/board.sqlite`. It has no authentication, uses separate resources and is intended only for local practice. Do not store secrets in process arguments.

Zig로 사용자와 게시글을 SQLite에 저장하고 Python으로 로컬 HTTP 요청을 받습니다. 위 순서로 빌드하고 테스트한 뒤 서버를 실행하세요. PUT은 등록과 수정을 겸합니다. 인증이 없는 학습용 예제이며 빌드 폴더를 지우면 데이터도 삭제됩니다.

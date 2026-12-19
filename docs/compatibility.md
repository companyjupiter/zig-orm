# Compatibility and upgrades / 호환성과 업그레이드

## Upgrade from 1.x

Existing 1.x drivers and plans remain available. Update the package hash and any consumer version checks. The [native local read adapters](native.md) are opt-in. No schema change is required.

## 2.x contract

The package name is zig_orm and the exported module is orm. The source version is available as `orm.version`. Version numbers follow [Semantic Versioning](https://semver.org/). Public behavior covers documented Model plan constructors, field selection, parameter order, nullability, result ownership, SQLite, PostgreSQL and MySQL/MariaDB driver methods, pool callbacks, observers and migration history. The [consumer contract](../examples/quickstart/src/compat.zig) exercises representative invariants against the packaged module.

- Patch versions correct defects without intentional API changes. Minor versions add compatible features. Document deprecations in the changelog before removing them in a major version.
- Removing or changing documented methods, changing tuple order or ownership, breaking history compatibility or raising the Zig minimum requires a major version. Preserve build.zig.zon fingerprint across releases.
- Error sets can grow. Include a fallback branch. SQL whitespace, compiler diagnostics, generated anonymous type names, internal C layouts, benchmark numbers and example programs are outside the compatibility contract.
- DuckDB and CockroachDB are experimental. Test them against a pinned version before upgrading. CI runs SQLite on Linux, macOS and Windows. Network drivers and Python migrations run on Linux. Windows uses SQLite amalgamation source via `-Dsqlite-source=PATH` in the package build.
- Use Zig 0.17.1. Pin dependencies to published tags or immutable commits. Retain the generated package hash in version control.

## Upgrade checklist

1. Back up data and test on a disposable copy. Save the previous manifest and lock in the compiler version.
2. Fetch the desired revision using the [installation instructions](../README.md). Keep the dependency name zig_orm and import name orm.
3. Check types and nullability with checkColumns. Review [driver errors](errors.md), SQL quoting and session cleanup. Copy borrowed strings before advancing cursors.
4. Choose either the SQLite user_version helper or the [history CLI](migrations.md) for a schema. No automatic conversion between histories is provided.
5. Run the consumer tests and your application integration suite before deployment. Rolling back a package does not undo DDL. Restore data or run a reviewed migration separately.

2.x에서는 문서화된 API와 바인딩 순서, 결과 소유권을 유지합니다. 오류 종류는 추가될 수 있으므로 기본 분기를 두세요. 기존 DB는 백업한 뒤 복제본에서 먼저 검증하세요. 패키지 버전을 되돌려도 스키마는 자동 복구되지 않습니다. DuckDB와 CockroachDB는 실험 단계입니다.

### Compiler support

Use the exact Zig version in `.zigversion` (0.17.1 for this release). CI checks Linux, macOS and Windows. Other compiler versions are unverified. Re-run the consumer contract before changing compilers. For offline development use `.zig_orm = .{ .path = "../zig-orm" }` in the app manifest's dependencies.

현재 검증한 컴파일러는 Zig 0.17.1입니다. 다른 버전은 소비자 테스트를 먼저 실행하세요.

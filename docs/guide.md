# Query and driver guide

[Install zig-orm](../README.md) · [한국어](guide.ko.md) · [Errors](errors.md)

Run the commands below from the repository root. SQL generation checks fields against the Zig model. Use `db.checkColumns(Model)` separately to inspect the live database.

### Filters and transactions

[Filtered reads](../examples/filters.zig) use `find` with a projection and options. Filters combine with AND by default or OR with `.combine = .any`. Bind in filter order, skipping `.is_null` and `.is_not_null`. An empty filter list reads all rows. Use `.order_by`, `.direction` and `.limit` for a bounded result.

[Transfers](../examples/transfer.zig) use `try db.transaction(context, callback)`. The callback receives the connection and context. Close cursors before returning. A callback or commit error triggers rollback. Reserve the connection for the callback and avoid nested transactions.

### Caller-owned results

[Batch example](../examples/batch.zig) uses `try db.fetchInto(Plan, args, &rows, &text)` to read the entire result. Text (including optional fields) is copied into the byte buffer before each cursor step. Keep both buffers alive and unchanged while reading. Insufficient capacity returns `RowBufferTooSmall` or `TextBufferTooSmall`. Discard partial contents on error. Use a cursor for unbounded results.

### PostgreSQL

Enable system libpq with `-Dpostgres=true`. Pass `-Dpq-lib=/absolute/path/to/lib` if it is outside the linker search path. The [integration example](../examples/integration/postgres.zig) runs against a disposable Docker container using a temporary table.

```sh
zig build -Dpostgres=true
sh examples/check-postgres.sh
```

Use `orm.Postgres.open(conninfo)` and `.postgres` plans with `run` and `query`. Binary bindings support BIGINT (i64), DOUBLE PRECISION (f64), BOOLEAN, TEXT and nullable values. VARCHAR results are accepted. Embedded zero bytes in text are rejected. libpq buffers the full result. Close the cursor to free it and invalidate text slices. Use `fetchInto` to read into your own buffers.

PostgreSQL supports `try db.transaction(context, callback)`. Nested calls fail with `NestedTransaction`. If a callback catches a server error but leaves the transaction failed, the helper rolls back and returns `TransactionAborted`. A lost connection during commit can return `CommitOutcomeUnknown`. Check persisted state before retrying. The example also exercises deferred constraints.

### Count matches before pagination

Pass the same options to `Users.find` and `Users.count`. The [shared example](../examples/integration/totals.zig) reads one row with `total: i64`, including zero for no matches. Filters and binding order stay the same. Sorting and limits apply only to the page. These are separate queries and concurrent writes can change the total.

For the second page of 20 rows, use `.{ .order_by = .name, .tie_breaker = .id, .limit = 20, .offset = 20 }`. Choose a unique tie-breaker for equal names. Both fields use the same direction. A nonzero offset requires an order and a limit. For runtime values use bind_limit and bind_offset. Count ignores the offset.

### MySQL and MariaDB prepared SQL

`Users.onDuplicateUpdate(.mysql, .name)` takes the insert fields in declaration order followed by the name to use on conflict. Any primary or unique key can trigger the update. The [fixture](../examples/integration/prepared.zig) runs generated SQL via the server CLI inside isolated Docker containers. Direct CRUD uses the optional MariaDB Connector/C adapter.

```sh
zig build mysql-plans mariadb-plans
sh examples/check-mysql.sh mysql
sh examples/check-mysql.sh mariadb
```

### SQLite, PostgreSQL and DuckDB upserts

`Users.onConflict(.sqlite, &.{.id}, &.{.age})` takes the same arguments as insert. If the ID already exists, only the age changes. Use an empty update list to skip a conflicting insert. The target must match a database primary key or unique constraint. Composite targets are supported. See the [SQLite](../examples/integration/users.zig) and [PostgreSQL](../examples/integration/postgres.zig) examples.

### Direct MySQL and MariaDB queries

With MariaDB Connector/C installed, set `PREFIX` to its installation directory containing `include/mariadb/mysql.h` and `lib/libmariadb`. The [client example](../examples/integration/mysql_client.zig) opens a UTF-8 connection, binds values with prepared statements and checks affected rows. Use `exec` for trusted schema SQL only. The scripts create temporary servers on random loopback ports. For nonstandard installs, set `MARIADB_PLUGIN_DIR` to the directory containing the MySQL authentication plugin.

```sh
zig build -Dmariadb-prefix="$PREFIX"
sh examples/check-client.sh mysql
sh examples/check-client.sh mariadb
```

If Connector/C is installed outside its standard location and MySQL 8 authentication fails, check for `caching_sha2_password.so` under `$PREFIX/lib/mariadb/plugin`. If present, set `MARIADB_PLUGIN_DIR="$PREFIX/lib/mariadb/plugin"` for the client check. Use a trusted installation directory.

Use `db.query(Plan, args)` for typed projections and counts. Connector/C buffers the complete result. Close the cursor before closing its connection. Copy text before the next fetch or cursor close. The adapter reads every integer width, FLOAT and DOUBLE into f64, TINYINT values 0 and 1 into bool, and string or blob columns into byte slices. See [field types](usage.md#field-types). Nullable fields use Zig optionals.

Use `try db.transaction(context, callback)` with transactional tables such as InnoDB. Propagate statement errors with `try` to roll back the callback. A handled statement error may still allow a commit. Keep DDL and manual transaction control outside the callback. Nested calls return `NestedTransaction`. If the server already ended the transaction, `TransactionEnded` does not guarantee rollback. Check persisted state before retrying an unknown commit outcome.

### Joining two models

The [authors and books example](../examples/integration/joins.zig) keeps authors without books.

```zig
const List = Authors.join(.sqlite, Books, .left, .id, .author_id,
    &.{.id}, &.{ .id, .title });
var rows = try db.query(List, .{});
defer rows.close();
```

Both sides may select the same column name. The result exposes `left_id`, `right_id` and `right_title`. A left join makes every right field optional. Use `.inner` for matching rows only. Keys must have the same Zig type after removing optionality. Both functions join two sources on one pair of keys, including self joins.

Use `joinWhere` to filter, sort and limit joined rows. Each filter and sort field names its side.

```zig
const Recent = Authors.joinWhere(.sqlite, Books, .left, .id, .author_id,
    &.{.id}, &.{ .id, .title }, .{
        .on = &.{.{ .field = .title, .op = .like }},
        .filters = &.{.{ .left = .{ .field = .id, .op = .gte } }},
        .order_by = &.{ .{ .left = .{ .field = .id } }, .{ .right = .{ .field = .id, .direction = .desc } } },
        .bind_limit = true,
    });
var recent = try db.query(Recent, .{ "Z%", 1, 20 });
```

`on` filters the right model inside the join condition, so a left join keeps authors without a matching book. A right-side entry in `filters` is a WHERE condition and drops them. Bind `on` values, `filters` values, limit, then offset. The limit counts joined rows. To limit parents instead, use a [relation](usage.md#filter-and-limit-relations). Databases place NULL differently when sorting.

### Create tables from models

```zig
const Create = Users.createTable(.sqlite, .{ .primary_key = &.{.id} });
_ = try db.run(Create, .{});
```

Review `Create.sql` before execution. Fields map to BIGINT, DOUBLE (DOUBLE PRECISION on PostgreSQL), BOOLEAN and TEXT. Optional fields allow NULL. List several required fields for a composite key. MySQL and MariaDB TEXT keys need custom DDL. The [join example](../examples/integration/joins.zig) uses temporary tables. Existing tables cause an error. This operation does not migrate existing schemas.

### Add one nullable column

Compare two declarations of the same table with `const Add = Authors.addColumnFrom(.sqlite, Original);`. Review `Add.sql` and verify the live schema matches Original before calling `try db.run(Add, .{})`. The [example](../examples/integration/joins.zig) preserves an existing author with a NULL bio. Compilation rejects dropped or retyped fields, required additions and multiple additions. This check compares Zig fields only. It does not inspect database constraints, record migration history or make repeated execution safe.

### Check live columns before migration

Use `try db.checkColumns(Original)` before applying the change and `try db.checkColumns(Authors)` afterward. MySQL and MariaDB use SHOW COLUMNS on the same connection, including temporary tables. TINYINT(1) matches BOOLEAN and BIGINT(20) matches BIGINT. PostgreSQL resolves the quoted table name through the current search path, including temporary tables. The [example](../examples/integration/joins.zig) checks live column names, declared SQL types and NOT NULL flags against the model. Column order is ignored. This strict check expects the declarations produced by createTable, so SQLite INTEGER and BIGINT are distinct. It excludes SQLite hidden columns and, outside DuckDB, generated columns and does not validate keys, indexes, defaults or constraints beyond nullability. It does not lock the schema across calls.

### Compile-time SELECT checks

```zig
const Find = Books.checkedSelect(.postgres,
    "SELECT title, id FROM books WHERE author_id = ? AND id >= ?");
var matches = try db.query(Find, .{ 1, 10 });
defer matches.close();
```

The [shared example](../examples/integration/joins.zig) uses a literal SELECT on one model. List fields explicitly. Optional WHERE comparisons support `=`, `<>`, `<`, `<=`, `>` and `>=` plus `IS NULL` and `IS NOT NULL`. Combine AND and OR with parentheses. AND binds more tightly than OR by default. For example, `(bio IS NULL OR id = ?) AND id <> ?` applies the exclusion to both alternatives. NULL checks consume no arguments. IN takes a nonempty parenthesized list of placeholders, BETWEEN binds both inclusive endpoints, and LIKE takes one text pattern. Use `NOT IN`, `NOT BETWEEN` or `NOT LIKE` to exclude matches, or set `.negate = true` on those filters. Include NULL rows explicitly with a clause such as `OR bio IS NULL`. List length is fixed at compile time. Pattern matching follows the database collation. Bind each value with `?` even on PostgreSQL. The compiler checks model names, infers the result and argument types, and generates quoted SQL with driver-specific placeholders. Keywords ignore case. Identifiers match the model exactly. Add `ORDER BY id DESC LIMIT 20 OFFSET 20` for an ordered page. One sort field is supported. LIMIT and OFFSET accept unsigned decimal constants or bound u32 values. For `WHERE id >= ? ORDER BY id LIMIT ? OFFSET ?`, pass `.{ min_id, page_size, offset }`. With find, set `.bind_limit = true` or `.bind_offset = true` to bind the corresponding value. OFFSET requires ORDER BY and LIMIT. Wildcards, inline filter values, comments, semicolons and joins are outside this subset. Use checkColumns separately to check the live schema.

### Insert several rows in one statement

```zig
const books = [_]Books.Row{
    .{ .id = 10, .author_id = 1, .title = "Zig" },
    .{ .id = 11, .author_id = 2, .title = null },
};
const Add = Books.insertMany(.sqlite, books.len);
_ = try db.run(Add, Books.batchArgs(books.len, &books));
```

The [shared example](../examples/integration/joins.zig) binds each row in field declaration order. The size is fixed at compile time. Use small batches to limit compiler and stack usage. The plan rejects empty batches and more than 65,535 parameters. Your database may impose a lower limit.

### Conditional updates and deletes

```zig
const Move = Books.updateFields(d, &.{ .author_id, .title }, &.{ .id, .author_id });
const changed = try db.run(Move, .{ new_author, title, book_id, previous_author });
```

Bind new values first, then the required equality conditions in order. All conditions must match. The [shared example](../examples/integration/joins.zig) also uses `Books.deleteBy(d, &.{ .id, .author_id })` to avoid deleting a reassigned book. These APIs require at least one non-nullable condition field. Multiple rows can match unless the database enforces uniqueness.

### Create an index

```zig
const ByAuthor = Books.createIndex(d, "books_by_author", &.{
    .{ .field = .author_id },
    .{ .field = .id, .direction = .desc },
}, .{});
_ = try db.run(ByAuthor, .{});
```

The [shared example](../examples/integration/joins.zig) creates a composite index. Use `.{ .unique = true }` for a unique index. Existing duplicate values may prevent creation. For MySQL and MariaDB TEXT columns, specify a positive character count such as `.{ .field = .label, .prefix = 3 }`. A unique prefix rejects both `abc-one` and `abc-two` coexisting, as the [client example](../examples/integration/mysql_client.zig) demonstrates. The server enforces byte limits for the selected character set. Index creation can implicitly commit a transaction on those engines. Run it outside transaction callbacks. `checkColumns` does not inspect indexes.

### CockroachDB compatibility example

Build with the PostgreSQL option above. With the CockroachDB 23.1.30 binary on PATH, run `sh examples/check-cockroach.sh`. Alternatively set `COCKROACH` to its executable path. The script starts an ephemeral in-memory node on random loopback ports without TLS or authentication and stops it on exit. Use an isolated development machine.

The [example](../examples/integration/cockroach.zig) uses `orm.Postgres` and `.postgres` plans for batch insertion, nullable reads, updates, deletes and callback rollback. It enables temporary tables for its session. Multi-node transactions and catalog checks are unverified.

### PostgreSQL and CockroachDB serialization retries

Use `try db.transactionRetry(3, context, callback)` for up to three attempts including the first. The adapter maps SQLSTATE 40001 to `error.SerializationFailure`. Only this error triggers immediate replay of the entire callback on an idle connection. Zero attempts is invalid. Other failures, including uncertain commits, return immediately. Plain `transaction` still runs once.

Propagate database errors and reserve `SerializationFailure` for the driver. Keep external effects such as sending email outside the callback. Database rollback does not undo changes to Zig state. The [retry example](../examples/integration/retry.zig) tests exhaustion, eventual success and a non-retryable duplicate key using server-generated failures.

### Embedded DuckDB

Point `zig build duckdb -Dduckdb-lib=/absolute/library/directory` at the directory containing the DuckDB 1.4.3 shared library. The [in-memory example](../examples/integration/duckdb.zig) opens `orm.DuckDb.open(":memory:")` and uses `.duckdb` plans. Prepared inserts, checked pagination, updates, deletes and a 5,000-row scan are covered. Query results are materialized. Copy text before advancing the cursor and close cursors before the database. Use `db.checkColumns(Items)` to compare names, types and nullability via DuckDB's table metadata. Text maps to VARCHAR. The example checks both sides of a nullable-column migration and runs a left join. Missing tables may surface as driver errors. Use `try db.transaction(context, callback)` for atomic writes. Inside the callback use only its connection argument, propagate errors and close cursors before returning. Nested calls on the callback handle return `NestedTransaction`. A failed callback triggers rollback. If a caught constraint error leaves DuckDB in an aborted state, a pre-commit probe detects it and returns `TransactionAborted` after rollback. The [batch upsert example](../examples/integration/upsert.zig) covers both selective updates and skipped duplicates.

### Batch upserts

```zig
const Save = Stock.onConflictMany(d, batch.len, &.{ .shop, .item }, &.{.qty});
_ = try db.run(Save, Stock.batchArgs(batch.len, &batch));
```

On SQLite, PostgreSQL and DuckDB, the [stock example](../examples/integration/upsert.zig) inserts new rows and updates only the quantity for an existing shop and item. An empty update list skips conflicts. Supply each key at most once per batch because engines handle repeated keys within one statement differently.

For MySQL 8.4 and MariaDB 11.4, use `Stock.onDuplicateMany(d, batch.len, &.{.qty})` with the same batch arguments. Each collision uses that row's incoming quantity. Any unique key may trigger the update. Select the matching dialect because MySQL uses an incoming row alias and MariaDB uses VALUES. A changed row counts as two affected rows on the example connection.

### Query and write rules

SQLite `run` and `prepareWrite` return zero for table and index creation even immediately after an insert. The [SQLite integration test](../examples/integration/users.zig) checks both counts. Trigger writes are excluded from the direct row count.

SQLite, PostgreSQL, DuckDB, MySQL and MariaDB reject embedded NUL bytes in custom SQL templates with `error.InvalidSql`. MySQL and MariaDB also reject them in raw exec statements, including comments. Binary values bound through Connector/C can still contain zeros. The [regression example](../examples/integration/plan_text.zig) verifies that a truncated DELETE cannot discard its WHERE clause. This check applies to SQL text. Supply data through bound parameters.

SQLite custom plans accept one statement. An extra command returns `error.MultipleStatements` before the first statement is stepped. Previously SQLite could execute the first command and silently ignore the rest. Use separate bound plans in a transaction for related writes. Reserve `db.exec` for trusted scripts. See the [SQLite integration test](../examples/integration/users.zig).

- Model fields support integers, `f64`, `bool`, `[]const u8`, enums, `orm.Uuid`, `orm.Date`, `orm.Timestamp`, `orm.Decimal(p, s)`, `orm.Json`, `orm.Blob`, custom types and their optionals. See [field types](usage.md#field-types) for column mappings and limits. Types beyond `i64`, `f64`, `bool` and text on server databases require 3.6. Insert values follow declaration order. Updates take new values first, then conditions. All matching rows can change.
- Use bound parameters for user input. Reserve `exec` for trusted SQL. Copy borrowed text before advancing or closing a cursor.
- The model describes the expected schema. Call `db.checkColumns(Users)` to compare live column names, declared types and nullability. This does not verify keys, indexes or uniqueness.
- SQLite rejects ambiguous double-quoted strings. Use single quotes for SQL literals. See [error handling and compatibility changes](errors.md).

Use `try Users.exists(db, .sqlite, .{ .filters = &.{.{ .field = .id }} }, .{id})` to check for a matching row. The [shared example](../examples/integration/joins.zig) combines a nullable field with an ID. Like count, exists ignores ordering and pagination. It selects a constant with LIMIT 1 and closes its cursor before returning. A separate write still needs its own constraint or transaction.

[Checked SELECT](../examples/integration/joins.zig) accepts `IN (?, ?)`, `BETWEEN ? AND ?` and `LIKE ?`. Use `NOT IN`, `NOT BETWEEN` or `NOT LIKE` to exclude matches, or set `.negate = true` on those filters. Include NULL rows explicitly with a clause such as `OR bio IS NULL`. Bind one value per placeholder from left to right. For example, `id IN (?, ?) AND name LIKE ?` takes `.{ 1, 2, "A%" }`.

For [keyset pagination](../examples/integration/joins.zig), use `.bind_after = true` on find with an order and limit. Bind filter values, the last sort value, the last tie-breaker if present, then the optional runtime limit. Use non-nullable fields whose combination is unique. Omit bind_after on page one. Offset cannot be combined with a cursor.

[Optimistic updates](../examples/integration/versioned.zig) use `Docs.updateVersioned(d, &.{.title}, &.{.id}, .revision)`. Bind the new title, ID and expected i64 revision. The same statement increments the revision on a match. Use a unique key. Zero affected rows can mean a missing row, a stale revision or an exhausted i64 counter. All writers must follow the same revision protocol.

For a guarded delete, use `Docs.deleteVersioned(d, &.{.id}, .revision)` with `.{ id, expected_revision }`. The [example](../examples/integration/versioned.zig) rejects a stale delete and removes the current revision. A zero count means the key or version no longer matches. Do not reuse key and revision pairs across different records.

Use `try tx.savepoint("optional_step", context, callback)` inside a SQLite, PostgreSQL, MySQL or MariaDB transaction. The [example](../examples/integration/savepoints.zig) handles a failed step and commits the surrounding changes. A successful savepoint still rolls back with its outer transaction. Use distinct names, avoid implicit commits and propagate cleanup errors.

[Runtime search](developer.md#runtime-filters) accepts bound limits, offsets and keyset cursors. Pass every optional filter value first, then cursor values, limit or offset as requested. Null omits only its filter.

Use `Books.findDistinct(d, &.{.author_id}, options)` or [SELECT DISTINCT](../examples/integration/joins.zig) to deduplicate selected rows before pagination. Sort only by projected fields. `Books.countDistinct(d, &.{.author_id}, options)` ignores page bounds and counts unique result rows, including one for NULL.

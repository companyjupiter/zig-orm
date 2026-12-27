#!/bin/sh
set -eu
zig_bin=${ZIG:-zig}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# SHARD=k/n runs every n-th check so shards can run side by side.
shard=${SHARD:-1/1}
index=0
check() {
    index=$((index + 1))
    if [ $(((index - 1) % ${shard#*/} + 1)) -ne "${shard%/*}" ]; then return; fi
    cat > "$tmp/check.zig" <<ZIG
const orm = @import("orm");
const U = orm.Model("users", struct { id: i64, name: []const u8 });
test {
    $1
}
ZIG
    if "$zig_bin" test -fno-emit-bin --dep orm -Mroot="$tmp/check.zig" -Morm=src/root.zig 2>"$tmp/log"; then
        echo "Unexpected success: $1" >&2
        exit 1
    fi
    grep -F "$2" "$tmp/log" || { cat "$tmp/log"; exit 1; }
}
check '_ = U.delete(.sqlite, .missing);' "has no member named 'missing'"
check 'const args: U.delete(.sqlite, .id).Args = .{"bad"}; _ = args;' "expected type 'i64'"
check '_ = U.onDuplicateUpdate(.postgres, .name);' 'onDuplicateUpdate requires MySQL or MariaDB'
check 'const args: U.onDuplicateUpdate(.mysql, .name).Args = .{1,"Ada",42}; _ = args;' "expected type '[]const u8'"
check '_ = U.onConflict(.sqlite, &.{}, &.{});' 'missing conflict target'
check '_ = U.onConflict(.postgres, &.{.id}, &.{.id});' 'cannot update a conflict key'
check '_ = U.onConflict(.mysql, &.{.id}, &.{});' 'onConflict requires SQLite, PostgreSQL or DuckDB'
check '_ = U.find(.sqlite, &.{.id}, .{.limit=3,.offset=3});' 'offset requires limit and order_by'
check '_ = U.find(.mysql, &.{.id}, .{.order_by=.id,.offset=3});' 'offset requires limit and order_by'
check '_ = U.find(.postgres, &.{.id}, .{.order_by=.id,.tie_breaker=.id});' 'tie_breaker requires a different order_by field'
check 'const db: orm.MySql = undefined; _ = try db.run(U.delete(.postgres, .id), .{1});' 'expected MySQL or MariaDB plan'
check '_ = U.join(.sqlite,U,.inner,.id,.name,&.{.id},&.{.id});' 'incompatible join key types'
check '_ = U.join(.postgres,U,.left,.id,.id,&.{.id,.id},&.{});' 'duplicate join projection'
check '_ = U.createTable(.sqlite,.{.primary_key=&.{.id,.id}});' 'duplicate primary key field'
check '_ = U.createTable(.mysql,.{.primary_key=&.{.name}});' 'TEXT primary key requires'
check '_ = orm.Model("x",struct{id:?i64}).createTable(.postgres,.{.primary_key=&.{.id}});' 'nullable primary key'
check '_ = orm.Model("users",struct{id:i64}).addColumnFrom(.sqlite,U);' 'migration removes a field'
check '_ = orm.Model("users",struct{id:i64,name:?[]const u8}).addColumnFrom(.postgres,U);' 'migration changes a field type'
check '_ = orm.Model("users",struct{id:i64,name:[]const u8,x:i64}).addColumnFrom(.mysql,U);' 'added field must be optional'
check '_ = orm.Model("users",struct{id:i64,name:[]const u8,x:?i64,y:?i64}).addColumnFrom(.sqlite,U);' 'add one column at a time'
check '_ = U.checkedSelect(.sqlite,"SELECT typo FROM users");' 'unknown SQL field: typo'
check '_ = U.checkedSelect(.sqlite,"SELECT id FROM other");' 'SQL table does not match model'
check '_ = U.checkedSelect(.sqlite,"SELECT id FROM users WHERE id=1");' 'expected SQL parameter ?'
check '_ = U.checkedSelect(.sqlite,"SELECT id FROM users WHERE id=?; DELETE FROM users");' 'unexpected trailing SELECT input'
check '_ = U.checkedSelect(.mysql,"SELECT id,id FROM users");' 'duplicate SQL field'
check '_ = U.checkedSelect(.mysql,"SELECT name FROM users WHERE name IS NOT TRUE");' 'expected SQL keyword NULL'
check '_ = U.checkedSelect(.postgres,"SELECT id FROM users WHERE name IS NULL OR");' 'expected SQL identifier'
check '_ = U.checkedSelect(.mysql,"SELECT id FROM users WHERE (id=? OR name=?");' 'unclosed filter group'
check '_ = U.checkedSelect(.postgres,"SELECT id FROM users WHERE id=?) OR name=?");' 'unexpected closing parenthesis'
check '_ = U.checkedSelect(.sqlite,"SELECT id FROM users WHERE ()");' 'expected SQL identifier'
check '_ = U.checkedSelect(.sqlite,"SELECT id FROM users ORDER BY typo");' 'unknown SQL field: typo'
check '_ = U.checkedSelect(.mysql,"SELECT id FROM users LIMIT 1 OFFSET 1");' 'OFFSET requires ORDER BY'
check '_ = U.checkedSelect(.postgres,"SELECT id FROM users LIMIT 4294967296");' 'page value exceeds u32'
check '_ = U.checkedSelect(.sqlite,"SELECT id FROM users LIMIT 1x");' 'expected unsigned decimal page value'
check '_ = U.checkedSelect(.mysql,"SELECT id FROM users ORDER BY id DESCENDING");' 'unexpected trailing SELECT input'
check '_ = U.find(.sqlite,&.{.id},.{.limit=1,.bind_limit=true});' 'limit cannot be both bound and constant'
check '_ = U.checkedSelect(.postgres,"SELECT id FROM users LIMIT ? OFFSET ?");' 'OFFSET requires ORDER BY'
check 'const args: U.checkedSelect(.mysql,"SELECT id FROM users LIMIT ?").Args = .{-1}; _ = args;' "type 'u32' cannot represent"
check '_ = U.insertMany(.postgres,0);' 'empty insert batch'
check '_ = U.insertMany(.mysql,32768);' 'too many insert parameters'
check '_ = U.deleteBy(.sqlite,&.{});' 'write requires at least one condition'
check '_ = U.updateFields(.postgres,&.{},&.{.id});' 'empty update field list'
check '_ = U.updateFields(.mysql,&.{.name,.name},&.{.id});' 'duplicate update field'
check '_ = U.deleteBy(.mariadb,&.{.id,.id});' 'duplicate write condition'
check '_ = U.createIndex(.sqlite,"idx",&.{},.{});' 'empty index'
check '_ = U.createIndex(.postgres,"idx",&.{.{.field=.id},.{.field=.id}},.{});' 'duplicate index field'
check '_ = U.createIndex(.mysql,"idx",&.{.{.field=.name}},.{});' 'TEXT index requires'
check '_ = U.createIndex(.sqlite,"idx;DROP",&.{.{.field=.id}},.{});' 'invalid SQL identifier'
check '_ = U.createIndex(.mysql,"idx",&.{.{.field=.name,.prefix=0}},.{});' 'index prefix must be positive'
check '_ = U.createIndex(.mariadb,"idx",&.{.{.field=.id,.prefix=3}},.{});' 'index prefixes require a TEXT field'
check '_ = U.createIndex(.postgres,"idx",&.{.{.field=.name,.prefix=3}},.{});' 'index prefixes require MySQL or MariaDB'
check 'const db: orm.DuckDb = undefined; _ = try db.run(U.delete(.sqlite, .id), .{1});' 'expected DuckDB plan'
check '_ = U.onConflictMany(.duckdb,2,&.{.id},&.{.name,.name});' 'duplicate conflict update'
check '_ = U.onConflictMany(.postgres,0,&.{.id},&.{});' 'empty insert batch'
check '_ = U.onDuplicateMany(.mysql,2,&.{});' 'empty duplicate update list'
check '_ = U.onDuplicateMany(.mariadb,2,&.{.name,.name});' 'duplicate update field'
check '_ = U.onDuplicateMany(.sqlite,2,&.{.name});' 'onDuplicateMany requires MySQL or MariaDB'
check '_ = U.find(.sqlite,&.{.id},.{.filters=&.{.{.field=.name,.op=.in_list}}});' 'IN requires a positive list_size only'
check '_ = U.find(.sqlite,&.{.id},.{.filters=&.{.{.field=.id,.op=.like}}});' 'LIKE requires text'
check '_ = U.summarize(.postgres,.name,null,false);' 'expected a numeric aggregate field'
check '_ = U.whereIn(&.{.name},.id,U.find(.sqlite,&.{.name},.{}),.cte);' 'incompatible subquery key'
check '_ = U.joinWhere(.sqlite,U,.left,.id,.id,&.{.id},&.{},.{.filters=&.{.{.right=.{.field=.missing}}}});' "has no member named 'missing'"
check '_ = U.joinWhere(.sqlite,U,.left,.id,.id,&.{.id},&.{},.{.limit=1,.offset=1});' 'offset requires limit and order_by'
check '_ = U.joinWhere(.mysql,U,.left,.id,.id,&.{.id},&.{},.{.order_by=&.{.{.left=.{.field=.id}},.{.left=.{.field=.id}}}});' 'duplicate order field'
check '_ = U.joinWhere(.postgres,U,.left,.id,.id,&.{.id},&.{},.{.on=&.{.{.field=.id,.op=.like}}});' 'LIKE requires text'
check '_ = U.joinWhere(.postgres,U,.left,.id,.id,&.{.id},&.{},.{.filters=&.{.{.left=.{.field=.id,.open_groups=1}}}});' 'unclosed filter group'
check '_ = U.joinWhere(.sqlite,U,.left,.id,.id,&.{.id},&.{},.{.limit=1,.bind_limit=true});' 'limit cannot be both bound and constant'
check 'const a: U.joinWhere(.sqlite,U,.left,.id,.id,&.{.id},&.{},.{.filters=&.{.{.right=.{.field=.id}}}}).Args = .{"x"}; _ = a;' "expected type 'i64'"
check '_ = orm.Relation(U,.id,U,.id,.many).planWhere(.sqlite,.{.children=.{.order_by=&.{.{.field=.id},.{.field=.id}}}});' 'duplicate order field'
check '_ = orm.Relation(U,.id,U,.id,.many).planWhere(.sqlite,.{.parents=.{.tie_breaker=.name,.limit=1}});' 'tie_breaker requires a different order_by field'
check '_ = orm.Relation(U,.id,U,.id,.many).planWhere(.sqlite,.{.parents=.{.bind_after=true,.limit=1}});' 'cursor requires order_by'
check '_ = orm.Relation(U,.name,U,.id,.many);' 'eager loading requires i64 keys'
check '_ = orm.ManyToMany(U,.id,U,.id,.id,U,.id);' 'distinct link keys required'
check 'const db: orm.Db = undefined; _ = try U.exists(db,.sqlite,.{.filters=&.{.{.field=.id}}},.{"bad"});' "expected type 'i64'"
check '_ = U.checkedSelect(.sqlite,"SELECT id FROM users WHERE id IN ()");' 'expected SQL parameter ?'
check '_ = U.checkedSelect(.postgres,"SELECT id FROM users WHERE id IN (?,2)");' 'expected SQL parameter ?'
check '_ = U.checkedSelect(.mysql,"SELECT id FROM users WHERE id BETWEEN ? OR ?");' 'expected SQL keyword AND'
check '_ = U.checkedSelect(.duckdb,"SELECT id FROM users WHERE id LIKE ?");' 'LIKE requires text'
check '_ = U.checkedSelect(.mariadb,"SELECT id FROM users WHERE id IN (?,?");' 'expected closing parenthesis after IN list'
check '_ = U.checkedSelect(.sqlite,"SELECT id FROM users WHERE id NOT = ?");' 'expected IN, BETWEEN or LIKE after NOT'
check '_ = U.checkedSelect(.postgres,"SELECT id FROM users WHERE id NOT LIKE ?");' 'LIKE requires text'
check '_ = U.find(.mysql,&.{.id},.{.filters=&.{.{.field=.id,.negate=true}}});' 'negate requires IN, BETWEEN or LIKE'
check '_ = U.find(.sqlite,&.{.id},.{.limit=5,.bind_after=true});' 'cursor requires order_by'
check '_ = U.find(.mysql,&.{.id},.{.order_by=.id,.bind_limit=true,.bind_after=true,.bind_offset=true});' 'cursor cannot be combined with offset'
check '_ = orm.Model("x",struct{id:?i64}).find(.postgres,&.{.id},.{.order_by=.id,.limit=5,.bind_after=true});' 'cursor fields must be non-nullable'
check '_ = U.find(.duckdb,&.{.id},.{.order_by=.id,.bind_after=true});' 'cursor requires limit'
check '_ = U.updateVersioned(.postgres,&.{.id},&.{.id},.name);' 'revision requires a non-nullable i64'
check '_ = U.updateVersioned(.sqlite,&.{.id},&.{.name},.id);' 'revision is updated automatically'
check '_ = U.updateVersioned(.mysql,&.{.name},&.{.id},.id);' 'revision cannot replace a write key'
check '_ = U.updateVersioned(.duckdb,&.{.name},&.{},.id);' 'write requires at least one condition'
check '_ = U.deleteVersioned(.postgres,&.{},.id);' 'write requires at least one condition'
check '_ = U.deleteVersioned(.sqlite,&.{.id},.id);' 'revision cannot replace a write key'
check '_ = U.deleteVersioned(.mysql,&.{.id},.name);' 'revision requires a non-nullable i64'
check 'const db: orm.Db = undefined; const W=struct{fn run(_:orm.Db,_:void)!void{}}; try db.savepoint("bad;name",{},W.run);' 'invalid SQL identifier'
check 'const db: orm.Db = undefined; _ = try U.search(db,@import("std").heap.page_allocator,.sqlite,&.{.id},.{.bind_limit=true},.{});' 'search requires one optional value per filter followed by all bound pagination arguments'
check 'const db: orm.Db = undefined; _ = try U.search(db,@import("std").heap.page_allocator,.sqlite,&.{.id},.{.bind_limit=true},.{-1});' "type 'u32' cannot represent"
check '_ = U.checkedSelect(.postgres,"SELECT DISTINCT name FROM users ORDER BY id");' 'DISTINCT ordering requires a projected field'
check '_ = U.findDistinct(.mysql,&.{.name},.{.order_by=.name,.tie_breaker=.id});' 'DISTINCT ordering requires a projected field'
check '_ = U.countDistinct(.sqlite,&.{},.{});' 'empty projection'
check 'const Find = U.select(.sqlite, &.{.name}, .id); const row: Find.Row = undefined; _ = row.id;' "no field named 'id'"
check '_ = orm.Pool(orm.Db, 0);' 'empty connection pool'
check 'var pool: orm.Pool(orm.Db, 1) = undefined; _ = try pool.fetchAll(@import("std").testing.allocator, U.select(.sqlite, &.{.name}, .id), .{1});' 'pool.fetchAll requires PostgreSQL'
check 'const db: orm.Native.Client(.postgres) = undefined; _ = try db.run(U.createTable(.postgres, .{}), .{});' 'expected INSERT, UPDATE or DELETE'
check 'const db: orm.Native.Client(.postgres) = undefined; _ = try db.run(U.delete(.mysql,.id), .{1});' 'expected a matching write plan'
check 'const db: orm.Db = undefined; _ = try db.one(U.select(.sqlite,&.{.name},.id), .{1});' 'one requires value fields'
check 'const B = orm.Model("b", struct {id:i64, b:?orm.Blob}); var stmt: orm.Db.PreparedRead(B.select(.sqlite,&.{.b},.id)) = undefined; _ = try stmt.one(.{1});' 'one requires value fields'
check 'const T = orm.Model("t", struct {id:i64, role:enum{a,b}, amount:orm.Decimal(10,2), doc:orm.Json}); _ = T.find(.postgres,&.{.id},.{.filters=&.{.{.field=.role,.op=.gt}}});' 'enum fields support equality only'
check 'const T = orm.Model("t", struct {id:i64, role:enum{a,b}, amount:orm.Decimal(10,2), doc:orm.Json}); _ = T.find(.mysql,&.{.id},.{.filters=&.{.{.field=.role,.op=.like}}});' 'enum fields support equality only'
check 'const T = orm.Model("t", struct {id:i64, role:enum{a,b}, amount:orm.Decimal(10,2), doc:orm.Json}); _ = T.find(.postgres,&.{.id},.{.order_by=.role});' 'enum fields support equality only'
check 'const T = orm.Model("t", struct {id:i64, role:enum{a,b}, amount:orm.Decimal(10,2), doc:orm.Json}); _ = T.find(.postgres,&.{.id},.{.order_by=.id,.tie_breaker=.role,.limit=5,.bind_after=true});' 'enum fields support equality only'
check 'const T = orm.Model("t", struct {id:i64, role:enum{a,b}, amount:orm.Decimal(10,2), doc:orm.Json}); _ = T.find(.sqlite,&.{.id},.{.filters=&.{.{.field=.amount,.op=.lt}}});' 'SQLite decimals support equality only'
check 'const T = orm.Model("t", struct {id:i64, role:enum{a,b}, amount:orm.Decimal(10,2), doc:orm.Json}); _ = T.find(.sqlite,&.{.id},.{.order_by=.amount});' 'SQLite decimals support equality only'
check 'const T = orm.Model("t", struct {id:i64, role:enum{a,b}, amount:orm.Decimal(10,2), doc:orm.Json}); _ = T.select(.postgres,&.{.id},.doc);' 'JSON fields support null checks only'
check 'const T = orm.Model("t", struct {id:i64, role:enum{a,b}, amount:orm.Decimal(10,2), doc:orm.Json}); _ = T.deleteBy(.mysql,&.{.doc});' 'JSON fields support null checks only'
check 'const T = orm.Model("t", struct {id:i64, role:enum{a,b}, amount:orm.Decimal(10,2), doc:orm.Json}); _ = T.find(.duckdb,&.{.id},.{.order_by=.doc});' 'JSON fields support null checks only'
check 'const T = orm.Model("t", struct {id:i64, role:enum{a,b}, amount:orm.Decimal(10,2), doc:orm.Json}); _ = T.findDistinct(.postgres,&.{.doc},.{});' 'JSON fields support null checks only'
check 'const T = orm.Model("t", struct {id:i64, role:enum{a,b}, amount:orm.Decimal(10,2), doc:orm.Json}); _ = T.createTable(.postgres,.{.primary_key=&.{.doc}});' 'JSON fields support null checks only'
check 'const T = orm.Model("t", struct {id:i64, role:enum{a,b}, amount:orm.Decimal(10,2), doc:orm.Json}); _ = T.createIndex(.postgres,"i",&.{.{.field=.doc}},.{});' 'JSON fields support null checks only'
check 'const T = orm.Model("t", struct {id:i64, role:enum{a,b}, amount:orm.Decimal(10,2), doc:orm.Json}); _ = T.summarize(.postgres,.amount,null,false);' 'expected an integer or f64 aggregate field'
check '_ = orm.Model("t",struct{v:orm.Decimal(38,31)}).createTable(.mysql,.{});' 'MySQL decimals support scale up to 30'
check '_ = orm.Model("t",struct{v:orm.Decimal(38,31)}).insert(.mariadb);' 'MySQL decimals support scale up to 30'
check '_ = orm.Decimal(39,2);' 'invalid Decimal precision or scale'
check '_ = orm.Decimal(4,5);' 'invalid Decimal precision or scale'
check 'const C=struct{v:i64, pub const Sql=i64;}; _ = orm.Model("t",struct{v:C}).createTable(.sqlite,.{});' 'custom type requires Sql, toSql and fromSql'
check 'const C=struct{v:?i64, pub const Sql=?i64; pub fn toSql(s:@This())Sql{return s.v;} pub fn fromSql(v:Sql)!@This(){return .{.v=v};}}; _ = orm.Model("t",struct{v:C}).createTable(.sqlite,.{});' 'Sql must be a built-in non-optional type'
check 'const C=struct{v:[]const u8, pub const Sql=[]const u8; pub const sql_buffer_len=4; pub fn toSql(s:@This())Sql{return s.v;} pub fn fromSql(v:Sql)!@This(){return .{.v=v};}}; _ = orm.Model("t",struct{v:C}).createTable(.sqlite,.{});' 'buffered custom type cannot hold slices'
check '_ = orm.Model("t",struct{v:enum(u8){a,_}}).createTable(.sqlite,.{});' 'enum must be exhaustive'
check '_ = orm.Model("t",struct{v:u64}).createTable(.sqlite,.{});' 'unsupported field type: u64'
check '_ = orm.Relation(orm.Model("p",struct{id:i32}),.id,orm.Model("c",struct{p:i64}),.p,.many);' 'eager loading requires i64 keys'
# Wide models and large batches must compile on every driver.
if [ "${shard%/*}" = 1 ]; then
    "$zig_bin" build-exe -fno-emit-bin -lc --dep orm -Mroot=examples/integration/wide.zig -Morm=src/root.zig
fi

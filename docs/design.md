# Architecture decision 001 · Typed relational core

Use Zig 0.14.1. Model(table, Row) derives a field enum from the struct. Static statements compile into sentinel-terminated SQL literals. Each operation returns a plan type exposing SQL, parameter tuple and result type. Values only enter the driver at bind time. Validate identifiers with a conservative ASCII grammar. Quote identifiers per dialect and number PostgreSQL parameters in binding order.

Start with equality on one required field for reads and targeted writes. Projection types are anonymous named-field structs. No implicit primary keys, joins, lazy fetches or global allocator. The SQLite adapter owns connections and prepared statements. Text inputs are copied by SQLite and text results are borrowed through the next cursor step or close. Drivers can allocate. Only statement generation promises no runtime allocation.

Keep database capabilities explicit. SQL rendering does not imply tested connectivity. Transactions belong to one connection. Add migration review before destructive DDL. A future document adapter can share field metadata and codecs but needs its own filters, atomicity and consistency model.

Acceptance requires a real in-memory CRUD round trip, projection and null handling, bound hostile text, dialect snapshots and compile rejection of invalid field/value pairs. Measure build time and binary size alongside latency and allocations before claiming zero overhead.

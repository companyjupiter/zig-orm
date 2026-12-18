# Security policy

Report suspected vulnerabilities privately to the repository maintainers. Use GitHub's private vulnerability reporting option in the Security tab when enabled. Otherwise contact a maintainer directly through an established private channel. Do not post sensitive reproductions to a public issue.

Include the affected commit or package version, Zig and database versions, platform, expected behavior, impact and a minimal reproduction using synthetic data. Remove credentials, database dumps, customer records and internal addresses.

The maintenance target is the latest 1.x patch. Development snapshots and experimental adapters receive best-effort fixes. Confirmed fixes should include a regression test, affected versions and mitigation or upgrade steps. Coordinate disclosure with the maintainers.

Use bound parameters for external values. Keep raw SQL, migration files and seed inputs trusted. Do not log credentials or unrestricted driver messages. A lost connection during commit can leave the outcome unknown. Verify persisted state before retrying.

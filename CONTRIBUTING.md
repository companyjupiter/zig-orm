# Contributing

Use the compiler in .zigversion and system SQLite. Start from a short branch off main. For a defect add a failing regression test before fixing it. For a new typed operation cover successful execution, invalid input, binding order, nullable results and ownership. Add compile-time rejection cases to check-types.sh.

```sh
zig fmt --check build.zig build.zig.zon src examples
zig build test
zig build test -Doptimize=ReleaseSafe
sh check-types.sh
zig build example
sh examples/check-dev.sh
python3 -B tools/test_migrate.py
(cd examples/quickstart && zig build test run)
```

Run relevant [integration checks](docs/guide.md) in disposable databases. Review the [compatibility policy](docs/compatibility.md). Include affected engines, local test results, known limitations and upgrade notes in your pull request. Avoid unrelated formatting changes. For confidential findings follow [SECURITY.md](SECURITY.md).

## User reports

Use the [reporting guide](docs/feedback.md) for setup problems and paired performance evidence. Verify defects with synthetic data before making changes. Link the report and a regression test in the pull request. Avoid publishing private connection information.

## Release procedure

1. Update build.zig.zon, orm.version and CHANGELOG.md together. Check the supported Zig release and update pinned checksums if needed.
2. Commit, run CI and dry-run `python3 .github/package.py /tmp/orm-dist --tag v2.10.0` for the corresponding version. Verify SHA256SUMS and the external consumer tests.
3. Only an authorized maintainer should push a matching vMAJOR.MINOR.PATCH tag on a reviewed main commit. This triggers [Release](.github/workflows/release.yml). It runs the full reusable CI suite, checks ancestry and version, then publishes a GitHub Release with a source archive and SHA256SUMS. Ordinary branch pushes cannot publish. Protect version tags in repository settings.
4. Verify the published digest before announcing it. Never overwrite a published tag or replace its assets silently.

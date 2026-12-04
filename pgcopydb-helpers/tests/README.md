# wal2json numbers scenarios

Lab harness for check 18 (`wal2json numbers`) and the `run-migration.sh` backstop. Not a customer-run script.

`./run-wal2json-numbers.sh` builds two Postgres images (wal2json 2.5 from tag `wal2json_2_5`, wal2json 2.6 from `wal2json_2_6`) with `wal_level=logical`, `autovacuum=off`, and `output_plugin_libraries` including wal2json (PG 16.16 requires that allow-list). It loads `billing.orders` **without ANALYZE**, and runs:

| Scenario | Plugin | wal2json | Data | Expect |
| --- | --- | --- | --- | --- |
| A | wal2json | 2.5 | ids around 2.08e18 | preflight FAIL, run-migration stops before copy |
| B | wal2json | 2.6+ | same big ids | preflight PASS, pgcopydb args include `--wal2json-numeric-as-string` |
| C | wal2json | 2.5 | small ids | preflight WARN, exit 0 |
| D | pgoutput | (unused) | big ids | preflight PASS |

Outputs land in `output/`, which is not committed. pgcopydb is stubbed (echoes its args) unless a real `pgcopydb` is already on PATH.

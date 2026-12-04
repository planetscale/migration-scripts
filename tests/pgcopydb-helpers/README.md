# wal2json numbers scenarios

Lab harness for check 18 (`wal2json numbers`) and the `run-migration.sh` backstop in `pgcopydb-helpers/`. It lives outside `pgcopydb-helpers/` because the templates copy `pgcopydb-helpers/*` onto every migration instance.

`./run-wal2json-numbers.sh` builds two Postgres images (wal2json 2.5 from tag `wal2json_2_5`, wal2json 2.6 from `wal2json_2_6`) with `wal_level=logical`, `autovacuum=off`, and `output_plugin_libraries` including wal2json (PG 16.16 requires that allow-list). It loads `billing.orders` **without ANALYZE**, and runs:

| Scenario | Plugin | wal2json | Data | Expect |
| --- | --- | --- | --- | --- |
| A | wal2json | 2.5 | ids around 2.08e18 | preflight FAIL, run-migration stops before copy |
| B | wal2json | 2.6+ | same big ids | preflight PASS, pgcopydb args include `--wal2json-numeric-as-string` |
| C | wal2json | 2.5 | small ids | preflight WARN, runs without the flag |
| D | pgoutput | (unused) | big ids | preflight PASS, `--publication`, no flag |
| E | wal2json | 2.5 | small ids plus a `numeric(38,18)` column | preflight FAIL naming the column, run-migration stops before copy |
| F | wal2json | 2.6+ | big ids, an open transaction makes the probe time out | preflight FAIL, run-migration stops before copy (fails closed) |
| G | wal2json | 2.6+ | as F, with `WAL2JSON_NUMERIC_AS_STRING=yes` | preflight WARN, pgcopydb args keep `--wal2json-numeric-as-string` |
| H | wal2json | 2.5, probe times out | big ids, `WAL2JSON_NUMERIC_AS_STRING=no` | preflight FAIL naming the column, run-migration stops before copy |
| I | wal2json | 2.5, probe times out | small ids, `WAL2JSON_NUMERIC_AS_STRING=no` | preflight WARN, runs without the flag |
| J | wal2json | 2.5, probe times out | big ids, table locked so the scan fails, `=no` | preflight FAIL, run-migration stops before copy |

Outputs land in `output/`, which is not committed. pgcopydb is stubbed (echoes its args) unless a real `pgcopydb` is already on PATH.

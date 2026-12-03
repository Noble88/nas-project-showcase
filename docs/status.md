# Verification and limitations

This snapshot was checked on December 2, 2026 Pacific with Python 3.12 on Windows and Node. Selected database/catalog checks use pglast 8.7 and Psycopg 3.3.6, supplied from an existing retained dependency environment. Dependencies and binary wheels are not included in the export.

| Export check | Result | What it does not prove |
|---|---|---|
| Processing queue and timing | 18 tests passed | Concurrent production reservation or scheduler throughput |
| NDS executor and inspection | 34 tests passed | A live PostgreSQL service, network interruption or production recovery |
| GND contracts and client integration | 29 tests passed | Execution of the exported SQL migrations or physical file admission |
| Command Center simulation | 128 tests passed | Real NAS access or a browser visual inspection |
| Fictional task walkthrough | Passed | NAS SQLite concurrency or recovery |

The Python suites use fake backends and temporary local fixtures. The NDS suite exercises the real parser; it does not connect to a PostgreSQL server. JavaScript tests exercise core state and a simulated DOM. Source syntax, JSON parsing, local Markdown links and outgoing content patterns are also checked. Automated scans do not prove that all possible sensitive information is absent.

## Reproduce

In a separate Python environment, install `requirements-tests.txt` if you want the NDS and client tests. Then run from the repository root:

```text
python -B -m unittest discover -s code/processing -p "test_*.py" -v
python -B code/tasks/demo.py
```

Run `python -B -m unittest discover -s tests -v` from `code/database`, and then from `code/catalog`. Run `node --test demos/command-center/*.test.cjs` from the repository root.

## Historical evidence, kept separate

The source project records isolated PostgreSQL NDS smoke tests and earlier GND qualification, plus synthetic domain scenarios. Those dated results concern their frozen source versions and specific environments. They are not rerun by exporting this repository. Current source may extend them. Private raw test logs and deployment receipts are intentionally excluded.

## Not delivered here

No production installer, service configuration, connection information, real catalog/task data, assets, independent backup guarantee, general file-recovery tool, or completed Library is provided. The SQL migrations are supplied for code inspection. Do not run them against an existing database. Source references to credentials describe interfaces; there are no supplied credential values.

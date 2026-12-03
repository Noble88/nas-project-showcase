# Code tour

## 1. Queue decisions and contracts

Read [policy.py](../code/processing/policy.py). `select_next` computes one eligible lane head without mutating the snapshot. Held or occupied workspaces cannot be overtaken within that lane. `Timing` separates completion deadlines from foreground blocking and uses generations to identify obsolete timers.

Read [contracts.py](../code/processing/contracts.py). It validates versioned instruction fields, numeric and message-size bounds, duplicate JSON fields, declared input types and receipt consistency. This is a runtime contract system, not a statically proved type system.

Run from the repository root:

```text
python -B -m unittest discover -s code/processing -p "test_*.py" -v
```

## 2. SQL execution and uncertainty

Start with [sql.py](../code/database/nds/sql.py), [executor.py](../code/database/nds/executor.py), and [unclog.py](../code/database/nds/unclog.py). The code uses the external PostgreSQL parser `pglast`, rather than pretending a regular expression can safely split arbitrary SQL. It associates an attempt with database/session/transaction identity before executing requested statements. Commit uncertainty and logging failure are separate outcomes.

These are selected candidate modules, including the worker and supervision adapter needed by the tests. No connection configuration or credentials are supplied. `postgres.py` is an adapter for an explicitly provided connection. Tests use fakes and require the parser/driver dependencies; see [status](status.md) for what was actually run on this export. Do not invoke the worker against a real instance.

## 3. Preservation catalog

[Contracts](../code/catalog/gnd/contracts.py), [manifest validation](../code/catalog/gnd/manifests.py) and [client](../code/catalog/gnd/client.py) show a bounded API around preservation operations. JSON schemas and fictional fixtures accompany the code. The SQL directory presents the evolving schema/functions/privilege boundaries. It is reference material; do not execute it against an existing database.

The public subset omits native runtime bindings, file-operation deployment and secret provisioning. Included contract/client tests should be run in isolation as described in the validation record. No server test result is implied by passing Python tests.

## 4. Task data model

[schema.sql](../code/tasks/schema.sql) is the first-release schema. [demo.py](../code/tasks/demo.py) initializes an in-memory database with invented tasks, demonstrates the unfinished view and checks a redacted-row invariant. It never opens the actual NAS inventory.

```text
python -B code/tasks/demo.py
```

## 5. Interface state

Open [index.html](../demos/command-center/index.html) locally. Inspect `core.js` for application state, `fixture-shell.js` for all data, and `ui.js` for rendering/interactions. The demo forbids network connections through its content security policy. It implements simulated failed, unavailable, unknown, partial and stale observations.

```text
node --test demos/command-center/*.test.cjs
```

The example commands require Python and Node respectively. They do not install a service or connect to the NAS.

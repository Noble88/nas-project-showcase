# The NAS — engineering showcase

A long-running personal systems project: storage organization, explicit work contracts, a request coordinator, database execution, preservation cataloging, task management, and an evolving interface for using the results.

This repository presents selected real implementation alongside a fictional interactive demonstration and a map of the wider project. It contains no personal archive, production database, media collection, credentials, deployment binding, or source Git history. **It is a technical snapshot, not an installer or a claim that the complete system is finished.**

## Start here

1. **Try the interface:** open [the Command Center demonstration](demos/command-center/index.html) locally after downloading the repository. It uses fictional data and resets on reload. GitHub's file viewer displays source; download the files to run it.
2. **Understand the system:** [architecture and component map](docs/architecture.md).
3. **Inspect real code:** [code tour](docs/code-tour.md), then [verification and limitations](docs/status.md).
4. **Explore the reasoning:** [correctness and failure behavior](docs/correctness.md), [preservation](docs/preservation.md), [Library experience](docs/library.md).

## What is technically interesting

- A scheduler separates pure queue-selection decisions from the transaction that actually reserves work.
- Requests and receipts have explicit structure, bounds, versions and failure meanings.
- A PostgreSQL worker parses SQL before execution and treats a lost commit reply as an unknown outcome, rather than automatically retrying.
- A catalog separates identities, locations, descriptions, evidence and publication state.
- The interface models independent workspaces and observed data freshness instead of presenting every failed read as empty content.
- The organization distinguishes mutable work, system internals and deliberately admitted preservation holdings.

## Included implementation

| Part | Included | Status of this export |
|---|---|---|
| Processing | Python queue policy, timers and contract validation | Selected implementation with local policy tests |
| Database execution (NDS) | SQL parsing, executor, durable journal, backend adapter and inspection logic | Candidate source; no database service bundled |
| Preservation catalog (GND) | Python contracts/client, JSON schemas and ten SQL migrations | Evolving candidate; SQL supplied for inspection, not automatic installation |
| Task system | Actual SQLite schema and a new fictional in-memory walkthrough | Schema from commissioned first release; no real rows |
| Command Center | HTML/CSS/JavaScript prototype and tests | Fictional local simulation; no NAS connection |
| Library | Design explanation and generic element record template | Design/workshop work, not a finished immersive application |
| Operations and coordination | Architecture, failure boundaries and provenance/update explanation | Authored public summaries; private operational records excluded |

See [how this snapshot was assembled](docs/provenance-and-updates.md) and [AI collaboration and authorship](docs/authorship.md). The public copy should be judged by inspectable behavior and explanations, not its file count.

Snapshot date: December 2, 2026 (Pacific).

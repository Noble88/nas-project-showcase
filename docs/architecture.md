# Architecture and responsibilities

The NAS is storage infrastructure. The broader project adds an operating model and applications around it. A mapped content share is not the entire system.

```mermaid
flowchart TB
    Reader[Owner / reader / collaborator] --> TCC[Command Center interface]
    Reader --> Library[Library experience — evolving design]
    TCC --> Task[Tasks and rich work environments]
    TCC --> Coordinator[Processing request coordinator]
    Coordinator --> Operations[Bounded operations / adapters]
    Operations --> NDS[Database execution system]
    NDS --> GND[Preservation catalog]
    Operations --> Files[File owner and evidence observation]
    GND -. publication and identity .-> Library
    Files -. verified content .-> Library
    Task --> Work[Mutable Work]
    Files --> Preserved[Preserved holdings — admission boundary]
    Coordinator --> Systems[System internals and operational ledger]
```

Arrows describe responsibilities and intended relationships, not a claim that every integration is commissioned. The current lightweight task inventory uses SQLite directly; it is not already served by NDS. The public interface demo does not connect to any of these services.

## Storage and organization

**Work** holds mutable projects and preparation. **Systems** holds service internals and shared technical guidance. **Preserved** is a separate intended destination for deliberately admitted holdings. Merely placing a file on the NAS does not prove preservation, catalog consistency or independent backup. Central staging provides an entry point for unfinished deposits.

## Processing and Command Center

The coordinator admits versioned instructions, chooses eligible work, reserves workspaces, dispatches finite operations, and records completion evidence. The desktop Command Center exposes operations and observations; closing an interface is different from stopping backend work. A newer workspace-interface simulation explores catalogs, independent panes, cloning, navigation and controlled refresh.

## NDS and GND

NDS owns database-execution mechanics: transactions, explicit native statements, result capture, durable association and uncertain outcomes. GND owns preservation meaning: identities, descriptions, relationships, publication and withdrawal. A database commit does not by itself establish that a physical file is safe or available.

## Tasks, Library and domain areas

A task row holds identity, goal, status and a relative environment pointer; richer reasoning lives in the environment. Library design concerns the reader's experience, navigation, access and relationships among items. Media/game/document domain areas have their own content and requirements. This showcase represents their technical responsibilities without including the underlying collections or personal writings.

## Coordination and evidence

The working project maintains explicit authority, bounded work items, attempts, evidence and recovery records. These controls are themselves evolving. Their existence does not prove every implementation correct or every reviewer qualified; unavailable review and incomplete checks must remain visible. Private operational control records are not reproduced here.

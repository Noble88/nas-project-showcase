# Correctness, uncertainty and failure

The most useful engineering claims here are precise and limited.

## A scheduler invariant

Given one valid snapshot, `select_next` chooses only a request whose workspace is open, unoccupied and not held. It considers the earliest queued request in each workspace. A later high-priority request cannot overtake that workspace's head.

The argument is visible in the implementation: build exactly one head per workspace, filter by the gate predicates, then choose the minimum ordering key. This proves a property of the selection function under its input assumptions. Concurrent dispatch still needs a transactional reservation and fresh validation. Unit tests illustrate cases; they are not a proof of the whole distributed system.

## Receipts have semantics

A successful receipt must declare quiescence. An invalid/rejected instruction must confirm no effects. Unknown completion is not silently mapped to failure, because a failed reply does not prove the operation failed. Likewise, requesting cancellation, observing an idle database connection and proving the old executor stopped are different observations.

## Lost COMMIT reply

The NDS executor records intent, registration and commit intent. If the commit reply is lost, it retains an unknown outcome and does not send another commit. An inspection routine compares the retained database history/session association and transaction state. It never treats a reused process number alone as sufficient evidence, nor automatically releases coordinator reservations.

## SQL parser boundary

Transactional mode accepts a defined set of parsed statement-node kinds. Explicit native mode has weaker rollback guarantees. Parser acceptance is only an input boundary: called code, sequence changes, previously committed statements and external effects still require separate reasoning. This is neither a general SQL sandbox nor a proof that every allowed statement is harmless.

## Files and catalog consistency

A catalog row, file bytes and a publication decision can change at different times. The broader design uses request identities, manifests, observed file receipts, held states and deliberate recovery rather than claiming a cross-filesystem/database atomic transaction. Admission, withdrawal, storage movement and deletion are separate operations.

## Freshness in the interface

The interface simulation exposes stale and incomplete observations. A refresh obtains a new observation; it does not rewrite the meaning of an old one. A failed read does not establish an empty collection. The prototype tests exercise state behavior with fictional providers; they do not qualify real network behavior.

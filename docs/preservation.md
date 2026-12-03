# Preservation and domain responsibilities

Preservation is a product boundary, not simply a storage folder. The design distinguishes an item, byte identity, occurrence/location, descriptive attributes, relationships, verification evidence and availability to a consumer.

The GND source includes schema and API work for preparing candidates, lifecycle transitions, relations/assessments, reads, privileges, occurrence batches, owner snapshots and shortcut content. These names describe source scope, not proof that every feature is commissioned.

A worked fictional flow:

1. A task prepares a fictional sound-study recording and its description in mutable work.
2. A bounded file owner observes the intended bytes and location; a proposed catalog request names the content explicitly.
3. Admission validates required evidence and publication conditions.
4. A reader consults the published catalog; the storage owner separately resolves and verifies the content.
5. If required evidence becomes invalid, a withdrawal decision changes availability. That does not itself delete the source or every existing copy.
6. Corrected readmission requires a deliberate new operation and consistent evidence.

The project has dated isolated PostgreSQL qualification, including synthetic Music-domain scenarios. These do not establish a live service serving real holdings, network-failure recovery or independently restored backups. The exported current ten-migration source also extends older tested versions; an old passing result cannot qualify later bytes.

Domain areas for music, games, documents and other material define their own meaning and admissibility. The repository contains none of their actual assets. The Library is a potential consumer of preserved content; it is not the storage-admission authority.

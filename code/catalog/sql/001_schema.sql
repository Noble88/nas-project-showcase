-- Candidate only. PostgreSQL 18. Apply in numerical order to an empty disposable DB.
BEGIN;
CREATE SCHEMA IF NOT EXISTS gnd;
CREATE SCHEMA IF NOT EXISTS gnd_api;
CREATE SCHEMA IF NOT EXISTS gnd_fixture;
CREATE TABLE IF NOT EXISTS gnd.schema_migration(version integer PRIMARY KEY, contract text NOT NULL, installed_at timestamptz NOT NULL DEFAULT clock_timestamp());
CREATE TABLE IF NOT EXISTS gnd.catalog_state(singleton boolean PRIMARY KEY DEFAULT true CHECK(singleton), generation bigint NOT NULL CHECK(generation>=0));
INSERT INTO gnd.catalog_state VALUES(true,0) ON CONFLICT DO NOTHING;
CREATE TABLE IF NOT EXISTS gnd.operation(
 id uuid PRIMARY KEY, flow_id uuid NOT NULL, action text NOT NULL, semantic_input jsonb NOT NULL,
 external_request_ref text, result jsonb NOT NULL, recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 ledger_sequence bigint GENERATED ALWAYS AS IDENTITY UNIQUE);
CREATE TABLE IF NOT EXISTS gnd.profile_version(
 profile_id uuid NOT NULL, version integer NOT NULL CHECK(version>0), owner_key text NOT NULL,
 definition jsonb NOT NULL CHECK(jsonb_typeof(definition)='object'), digest text NOT NULL CHECK(digest ~ '^[0-9a-f]{64}$'),
 PRIMARY KEY(profile_id,version));
CREATE TABLE IF NOT EXISTS gnd.profile_set(
 id uuid PRIMARY KEY, members jsonb NOT NULL CHECK(jsonb_typeof(members)='array'),
 requirements jsonb NOT NULL CHECK(jsonb_typeof(requirements)='array'), digest text NOT NULL CHECK(digest ~ '^[0-9a-f]{64}$'));
CREATE TABLE IF NOT EXISTS gnd.profile_set_member(
 set_id uuid NOT NULL REFERENCES gnd.profile_set(id),profile_id uuid NOT NULL,version integer NOT NULL,
 PRIMARY KEY(set_id,profile_id), FOREIGN KEY(profile_id,version) REFERENCES gnd.profile_version);
CREATE TABLE IF NOT EXISTS gnd.entity(
 id uuid PRIMARY KEY, kind text NOT NULL CHECK(kind IN ('organization','environment','item','reference')),
 name text NOT NULL CHECK(length(name)>0), name_key text GENERATED ALWAYS AS(lower(name)) STORED,
 owner_key text NOT NULL, parent_id uuid REFERENCES gnd.entity(id), row_version bigint NOT NULL DEFAULT 1 CHECK(row_version>0),
 facts jsonb NOT NULL DEFAULT '{}', CHECK(parent_id IS DISTINCT FROM id));
CREATE INDEX IF NOT EXISTS entity_parent ON gnd.entity(parent_id);
CREATE INDEX IF NOT EXISTS entity_name ON gnd.entity(name_key,id);
CREATE TABLE IF NOT EXISTS gnd.environment(
 entity_id uuid PRIMARY KEY REFERENCES gnd.entity(id), profile_set_id uuid NOT NULL REFERENCES gnd.profile_set(id),
 row_version bigint NOT NULL DEFAULT 1 CHECK(row_version>0));
CREATE TABLE IF NOT EXISTS gnd.item(
 entity_id uuid PRIMARY KEY REFERENCES gnd.entity(id), kind text NOT NULL CHECK(kind IN ('file','directory','shortcut')),
 environment_id uuid NOT NULL REFERENCES gnd.environment(entity_id),
 state text NOT NULL CHECK(state IN ('preparing','admitted','withdrawn','retired')),
 current_revision_id uuid, admission_profile_set_id uuid NOT NULL REFERENCES gnd.profile_set(id),
 row_version bigint NOT NULL DEFAULT 1 CHECK(row_version>0),CHECK(state='preparing' OR current_revision_id IS NOT NULL));
CREATE INDEX IF NOT EXISTS item_environment_state ON gnd.item(environment_id,state);
CREATE TABLE IF NOT EXISTS gnd.content_revision(
 id uuid PRIMARY KEY, item_id uuid NOT NULL REFERENCES gnd.item(entity_id), revision_no integer NOT NULL CHECK(revision_no>0),
 manifest_digest text NOT NULL CHECK(manifest_digest ~ '^[0-9a-f]{64}$'), creating_operation uuid NOT NULL REFERENCES gnd.operation(id) DEFERRABLE INITIALLY DEFERRED,
 recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 UNIQUE(item_id,revision_no), UNIQUE(item_id,id));
DO $$ BEGIN IF NOT EXISTS(SELECT 1 FROM pg_constraint WHERE conname='item_current_revision_fk' AND conrelid='gnd.item'::regclass) THEN
 ALTER TABLE gnd.item ADD CONSTRAINT item_current_revision_fk FOREIGN KEY(entity_id,current_revision_id) REFERENCES gnd.content_revision(item_id,id) DEFERRABLE INITIALLY DEFERRED;
END IF; END $$;
CREATE TABLE IF NOT EXISTS gnd.representation(
 id uuid PRIMARY KEY, sha256 text NOT NULL CHECK(sha256 ~ '^[0-9a-f]{64}$'), byte_length bigint NOT NULL CHECK(byte_length>=0),media_type text NOT NULL,
 UNIQUE(sha256,byte_length));
CREATE TABLE IF NOT EXISTS gnd.revision_member(
 revision_id uuid NOT NULL REFERENCES gnd.content_revision(id),member_key text NOT NULL CHECK(length(member_key)>0),
 kind text NOT NULL CHECK(kind IN ('file','directory','shortcut')),representation_id uuid REFERENCES gnd.representation(id),
 child_item_id uuid,child_revision_id uuid,shortcut_target_id uuid REFERENCES gnd.entity(id),required boolean NOT NULL,
 PRIMARY KEY(revision_id,member_key),FOREIGN KEY(child_item_id,child_revision_id) REFERENCES gnd.content_revision(item_id,id),
 CHECK((kind='file' AND representation_id IS NOT NULL AND child_item_id IS NULL AND child_revision_id IS NULL AND shortcut_target_id IS NULL)
 OR (kind='directory' AND representation_id IS NULL AND child_item_id IS NOT NULL AND child_revision_id IS NOT NULL AND shortcut_target_id IS NULL)
 OR (kind='shortcut' AND representation_id IS NULL AND child_item_id IS NULL AND child_revision_id IS NULL AND shortcut_target_id IS NOT NULL)));
CREATE INDEX IF NOT EXISTS member_child ON gnd.revision_member(child_item_id,child_revision_id);
CREATE TABLE IF NOT EXISTS gnd.candidate(
 id uuid PRIMARY KEY,flow_id uuid NOT NULL,item_id uuid NOT NULL REFERENCES gnd.item(entity_id),revision_id uuid NOT NULL,
 manifest jsonb NOT NULL,manifest_digest text NOT NULL CHECK(manifest_digest ~ '^[0-9a-f]{64}$'),expected_revisions jsonb NOT NULL,
 state text NOT NULL CHECK(state IN ('sealed','placed','published','abandoned')),row_version bigint NOT NULL DEFAULT 1 CHECK(row_version>0),
 FOREIGN KEY(item_id,revision_id) REFERENCES gnd.content_revision(item_id,id),UNIQUE(revision_id));
CREATE TABLE IF NOT EXISTS gnd.file_receipt(
 id uuid PRIMARY KEY, flow_id uuid NOT NULL,candidate_id uuid NOT NULL REFERENCES gnd.candidate(id),
 manifest_digest text NOT NULL CHECK(manifest_digest ~ '^[0-9a-f]{64}$'),receipt jsonb NOT NULL,receipt_digest text NOT NULL CHECK(receipt_digest ~ '^[0-9a-f]{64}$'),
 provenance jsonb NOT NULL,authorization_binding jsonb NOT NULL,imported_by name NOT NULL,imported_at timestamptz NOT NULL DEFAULT clock_timestamp());
CREATE TABLE IF NOT EXISTS gnd.occurrence(
 id uuid PRIMARY KEY,revision_id uuid NOT NULL,member_key text NOT NULL,root_id text NOT NULL,relative_path text NOT NULL,path_key text NOT NULL,
 state text NOT NULL CHECK(state IN ('pending','published','withdrawn','unavailable')),verified_receipt_id uuid REFERENCES gnd.file_receipt(id),
 row_version bigint NOT NULL DEFAULT 1 CHECK(row_version>0),FOREIGN KEY(revision_id,member_key) REFERENCES gnd.revision_member,
 CHECK(length(root_id)>0 AND length(relative_path)>0));
CREATE UNIQUE INDEX IF NOT EXISTS occurrence_active_path ON gnd.occurrence(root_id,path_key) WHERE state IN ('pending','published');
CREATE INDEX IF NOT EXISTS occurrence_revision ON gnd.occurrence(revision_id,state);
CREATE TABLE IF NOT EXISTS gnd.assessment(
 id uuid PRIMARY KEY,item_id uuid NOT NULL,revision_id uuid NOT NULL,profile_set_id uuid NOT NULL REFERENCES gnd.profile_set(id),requirement_id text NOT NULL,
 work_state text NOT NULL CHECK(work_state IN ('not_started','in_progress','completed','blocked','deferred','unobtainable')),
 result text CHECK(result IN ('value_found','checked_absent','not_applicable')),applicability_reason text,
 evidence jsonb NOT NULL,assessor jsonb NOT NULL,operation_id uuid NOT NULL REFERENCES gnd.operation(id) DEFERRABLE INITIALLY DEFERRED,value_identity jsonb NOT NULL,value_version bigint NOT NULL CHECK(value_version>=0),
 is_current boolean NOT NULL DEFAULT true,recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 FOREIGN KEY(item_id,revision_id) REFERENCES gnd.content_revision(item_id,id),
 CHECK((work_state='completed' AND result IS NOT NULL) OR (work_state<>'completed' AND result IS NULL)),
 CHECK(result IS DISTINCT FROM 'not_applicable' OR (applicability_reason IS NOT NULL AND length(applicability_reason)>0)));
CREATE UNIQUE INDEX IF NOT EXISTS assessment_current ON gnd.assessment(item_id,revision_id,profile_set_id,requirement_id) WHERE is_current;
CREATE INDEX IF NOT EXISTS assessment_binding ON gnd.assessment(item_id,revision_id,profile_set_id);
CREATE TABLE IF NOT EXISTS gnd.relation_type(
 type_id text NOT NULL,version integer NOT NULL CHECK(version>0),owner_key text NOT NULL,definition jsonb NOT NULL,
 PRIMARY KEY(type_id,version));
CREATE TABLE IF NOT EXISTS gnd.relation(
 id uuid PRIMARY KEY,type_id text NOT NULL,type_version integer NOT NULL,source_id uuid NOT NULL REFERENCES gnd.entity(id),target_id uuid NOT NULL REFERENCES gnd.entity(id),
 source_revision_id uuid,target_revision_id uuid,responsible_environment_id uuid NOT NULL REFERENCES gnd.environment(entity_id),
 basis text NOT NULL,evidence jsonb NOT NULL,state text NOT NULL CHECK(state IN ('proposed','accepted','disputed','rejected','superseded')),
 actor jsonb NOT NULL,reason text NOT NULL,row_version bigint NOT NULL DEFAULT 1 CHECK(row_version>0),
 FOREIGN KEY(type_id,type_version) REFERENCES gnd.relation_type,
 FOREIGN KEY(source_id,source_revision_id) REFERENCES gnd.content_revision(item_id,id),FOREIGN KEY(target_id,target_revision_id) REFERENCES gnd.content_revision(item_id,id));
CREATE INDEX IF NOT EXISTS relation_source ON gnd.relation(source_id,state);
CREATE INDEX IF NOT EXISTS relation_target ON gnd.relation(target_id,state);
CREATE TABLE IF NOT EXISTS gnd.lifecycle_event(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),operation_id uuid NOT NULL REFERENCES gnd.operation(id) DEFERRABLE INITIALLY DEFERRED,
 action text NOT NULL,recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),subjects jsonb NOT NULL,explanation text NOT NULL,
 UNIQUE(operation_id,action));
CREATE INDEX IF NOT EXISTS event_time ON gnd.lifecycle_event(recorded_at,id);
CREATE INDEX IF NOT EXISTS event_subjects ON gnd.lifecycle_event USING gin(subjects);
CREATE TABLE IF NOT EXISTS gnd.derivation(
 event_id uuid NOT NULL REFERENCES gnd.lifecycle_event(id),source_item_id uuid NOT NULL,source_revision_id uuid NOT NULL,
 result_item_id uuid NOT NULL,result_revision_id uuid NOT NULL,source_range jsonb,
 PRIMARY KEY(event_id,source_item_id,result_item_id),FOREIGN KEY(source_item_id,source_revision_id) REFERENCES gnd.content_revision(item_id,id),
 FOREIGN KEY(result_item_id,result_revision_id) REFERENCES gnd.content_revision(item_id,id));
CREATE TABLE IF NOT EXISTS gnd.withdrawal_case(
 id uuid PRIMARY KEY,flow_id uuid NOT NULL,item_ids uuid[] NOT NULL CHECK(cardinality(item_ids)>0),context jsonb NOT NULL,shared_dependencies jsonb NOT NULL,
 state text NOT NULL CHECK(state IN ('pending','complete','readmitted','retired')),file_receipts jsonb NOT NULL DEFAULT '[]',row_version bigint NOT NULL DEFAULT 1 CHECK(row_version>0));
CREATE TABLE IF NOT EXISTS gnd.path_lease(
 occurrence_id uuid PRIMARY KEY REFERENCES gnd.occurrence(id),case_id uuid NOT NULL REFERENCES gnd.withdrawal_case(id),
 root_id text NOT NULL,path_key text NOT NULL,occurrence_version bigint NOT NULL,UNIQUE(root_id,path_key));
CREATE TABLE IF NOT EXISTS gnd_fixture.document_facts(
 item_id uuid NOT NULL,revision_id uuid NOT NULL,classification text,format text,value_version bigint NOT NULL DEFAULT 1 CHECK(value_version>0),
 PRIMARY KEY(item_id,revision_id),FOREIGN KEY(item_id,revision_id) REFERENCES gnd.content_revision(item_id,id));
CREATE TABLE IF NOT EXISTS gnd_fixture.media_facts(
 item_id uuid NOT NULL,revision_id uuid NOT NULL,duration numeric CHECK(duration>=0),origin text,value_version bigint NOT NULL DEFAULT 1 CHECK(value_version>0),
 PRIMARY KEY(item_id,revision_id),FOREIGN KEY(item_id,revision_id) REFERENCES gnd.content_revision(item_id,id));
CREATE TABLE IF NOT EXISTS gnd.content_time_assertion(
 id uuid PRIMARY KEY,item_id uuid NOT NULL,revision_id uuid NOT NULL,
 precision text NOT NULL CHECK(precision IN ('instant','day','month','year')),original_text text NOT NULL,
 timezone_name text,timezone_assumption text,exact_instant timestamptz,evidence jsonb NOT NULL,
 supersedes_id uuid REFERENCES gnd.content_time_assertion(id),operation_id uuid NOT NULL REFERENCES gnd.operation(id) DEFERRABLE INITIALLY DEFERRED,
 recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 FOREIGN KEY(item_id,revision_id) REFERENCES gnd.content_revision(item_id,id),
 CHECK((precision='instant' AND exact_instant IS NOT NULL AND timezone_name IS NOT NULL) OR (precision<>'instant' AND exact_instant IS NULL)),
 CHECK(supersedes_id IS DISTINCT FROM id));
INSERT INTO gnd.schema_migration VALUES(1,'gnd.candidate.contract.1',clock_timestamp()) ON CONFLICT DO NOTHING;
COMMIT;

-- Installation input: an administrator must explicitly pre-provision these
-- NOLOGIN group roles. This migration creates no cluster roles or credentials.
BEGIN;
DO $$ DECLARE name text; r record; BEGIN
 FOREACH name IN ARRAY ARRAY['gnd_owner','gnd_application','gnd_receipt_importer','gnd_inspector'] LOOP
 SELECT * INTO r FROM pg_roles WHERE rolname=name;
 IF NOT FOUND OR r.rolcanlogin OR r.rolsuper OR r.rolcreatedb OR r.rolcreaterole OR r.rolreplication OR r.rolbypassrls THEN
 RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='Pre-provisioned restricted NOLOGIN GND roles required'; END IF;
 IF EXISTS(SELECT 1 FROM pg_auth_members am JOIN pg_roles granted ON granted.oid=am.roleid WHERE am.member=r.oid) THEN
 RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='GND group roles must not inherit another role'; END IF;
 END LOOP;
END $$;
REVOKE ALL ON SCHEMA gnd,gnd_fixture,gnd_api FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA gnd,gnd_fixture FROM PUBLIC,gnd_application,gnd_receipt_importer,gnd_inspector;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA gnd,gnd_fixture FROM PUBLIC,gnd_application,gnd_receipt_importer,gnd_inspector;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA gnd,gnd_api FROM PUBLIC,gnd_application,gnd_receipt_importer,gnd_inspector;
ALTER SCHEMA gnd OWNER TO gnd_owner;
ALTER SCHEMA gnd_api OWNER TO gnd_owner;
ALTER SCHEMA gnd_fixture OWNER TO gnd_owner;
DO $$ DECLARE r record; BEGIN
 FOR r IN SELECT n.nspname,c.relname,c.relkind FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname IN ('gnd','gnd_fixture') AND c.relkind='r' LOOP
 EXECUTE format('ALTER TABLE %I.%I OWNER TO gnd_owner',r.nspname,r.relname); END LOOP;
 FOR r IN SELECT p.oid::regprocedure signature FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname IN ('gnd','gnd_api') LOOP EXECUTE format('ALTER FUNCTION %s OWNER TO gnd_owner',r.signature); END LOOP;
END $$;
GRANT USAGE ON SCHEMA gnd_api TO gnd_application,gnd_receipt_importer,gnd_inspector;
DO $$ DECLARE action text; BEGIN FOREACH action IN ARRAY ARRAY['profile_register','organization_record','environment_configure','reference_record','candidate_prepare','candidate_abandon','assessment_record','relation_record','relation_decide','admit_publish','metadata_amend','withdraw_begin','withdraw_complete','readmit_publish','derive_publish','retire','inventory_search','item_context','relation_neighbors','assessment_queue','candidate_inspect','operation_inspect','history_list','review_list'] LOOP
 EXECUTE format('GRANT EXECUTE ON FUNCTION gnd_api.%I(jsonb) TO gnd_application',action||'_v1'); END LOOP;
 FOREACH action IN ARRAY ARRAY['candidate_inspect','operation_inspect','history_list','review_list','inventory_search','item_context','relation_neighbors','assessment_queue'] LOOP
 EXECUTE format('GRANT EXECUTE ON FUNCTION gnd_api.%I(jsonb) TO gnd_inspector',action||'_v1'); END LOOP; END $$;
GRANT EXECUTE ON FUNCTION gnd_api.receipt_import_v1(jsonb) TO gnd_receipt_importer;
-- The importer can inspect bindings but cannot call general writes or read arbitrary tables.
GRANT EXECUTE ON FUNCTION gnd_api.candidate_inspect_v1(jsonb),gnd_api.operation_inspect_v1(jsonb) TO gnd_receipt_importer;
ALTER DEFAULT PRIVILEGES FOR ROLE gnd_owner IN SCHEMA gnd,gnd_fixture REVOKE ALL ON TABLES FROM PUBLIC;
ALTER DEFAULT PRIVILEGES FOR ROLE gnd_owner IN SCHEMA gnd,gnd_api REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;
INSERT INTO gnd.schema_migration VALUES(7,'gnd.candidate.contract.1',clock_timestamp()) ON CONFLICT DO NOTHING;
COMMIT;

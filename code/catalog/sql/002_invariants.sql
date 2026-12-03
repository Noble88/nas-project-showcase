BEGIN;
CREATE OR REPLACE FUNCTION gnd.canonical_json(v jsonb) RETURNS text LANGUAGE plpgsql IMMUTABLE STRICT SET search_path=pg_catalog AS $$
#variable_conflict use_variable
DECLARE t text; BEGIN
 CASE jsonb_typeof(v)
 WHEN 'object' THEN SELECT '{'||coalesce(string_agg(to_jsonb(key)::text||':'||gnd.canonical_json(value),',' ORDER BY key COLLATE "C"),'')||'}' INTO t FROM jsonb_each(v);
 WHEN 'array' THEN SELECT '['||coalesce(string_agg(gnd.canonical_json(value),',' ORDER BY ord),'')||']' INTO t FROM jsonb_array_elements(v) WITH ORDINALITY a(value,ord);
 ELSE t:=v::text; END CASE; RETURN t; END $$;
CREATE OR REPLACE FUNCTION gnd.digest_json(v jsonb) RETURNS text LANGUAGE sql IMMUTABLE STRICT SET search_path=pg_catalog AS $$SELECT encode(sha256(convert_to(gnd.canonical_json(v),'UTF8')),'hex')$$;
CREATE OR REPLACE FUNCTION gnd.refuse(code text,message text,details jsonb DEFAULT '{}') RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog AS $$
#variable_conflict use_variable
BEGIN RAISE EXCEPTION USING ERRCODE='GN001',MESSAGE=message,DETAIL=jsonb_build_object('code',code,'message',message,'details',details)::text; END $$;
CREATE OR REPLACE FUNCTION gnd.need(ok boolean,code text,message text,details jsonb DEFAULT '{}') RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog AS $$
#variable_conflict use_variable
BEGIN IF ok IS DISTINCT FROM true THEN PERFORM gnd.refuse(code,message,details); END IF; END $$;
CREATE OR REPLACE FUNCTION gnd.path_key(p text) RETURNS text LANGUAGE plpgsql IMMUTABLE SET search_path=pg_catalog AS $$
#variable_conflict use_variable
DECLARE part text; BEGIN
 IF p IS NULL OR p='' OR p ~ '(^[/\\]|[:\\]|//|[[:cntrl:]])' THEN PERFORM gnd.refuse('manifest_mismatch','Unsafe relative path'); END IF;
 FOREACH part IN ARRAY string_to_array(p,'/') LOOP
 IF part IN ('.','..','') OR part ~ '[. ]$' OR part ~ '[<>"|?*]' OR upper(split_part(part,'.',1)) ~ '^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])$' THEN PERFORM gnd.refuse('manifest_mismatch','Unsafe path component'); END IF;
 END LOOP; RETURN normalize(casefold(normalize(p,NFC) COLLATE pg_catalog.pg_unicode_fast),NFC); END $$;
CREATE OR REPLACE FUNCTION gnd.immutable_row() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog AS $$
#variable_conflict use_variable
BEGIN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='Immutable GND evidence cannot be updated or deleted'; END $$;
DO $$ DECLARE t text; BEGIN FOREACH t IN ARRAY ARRAY['profile_version','profile_set','profile_set_member','content_revision','representation','revision_member','file_receipt','relation_type','lifecycle_event','derivation','content_time_assertion'] LOOP
 IF NOT EXISTS(SELECT 1 FROM pg_trigger WHERE tgname='immutable_evidence' AND tgrelid=('gnd.'||t)::regclass) THEN
 EXECUTE format('CREATE TRIGGER immutable_evidence BEFORE UPDATE OR DELETE ON gnd.%I FOR EACH ROW EXECUTE FUNCTION gnd.immutable_row()',t); END IF;
 END LOOP; END $$;
CREATE OR REPLACE FUNCTION gnd.entity_guard() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog AS $$
#variable_conflict use_variable
BEGIN
 IF NEW.parent_id IS NOT NULL AND EXISTS(WITH RECURSIVE parents AS(SELECT id,parent_id FROM gnd.entity WHERE id=NEW.parent_id UNION SELECT e.id,e.parent_id FROM gnd.entity e JOIN parents p ON e.id=p.parent_id) SELECT 1 FROM parents WHERE id=NEW.id) THEN
 RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='Structural containment cycle'; END IF; RETURN NEW; END $$;
DROP TRIGGER IF EXISTS entity_parent_guard ON gnd.entity;
CREATE TRIGGER entity_parent_guard BEFORE INSERT OR UPDATE OF parent_id ON gnd.entity FOR EACH ROW EXECUTE FUNCTION gnd.entity_guard();
CREATE OR REPLACE FUNCTION gnd.member_guard() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog AS $$
#variable_conflict use_variable
BEGIN
 IF NEW.child_revision_id IS NOT NULL AND (NEW.child_revision_id=NEW.revision_id OR EXISTS(WITH RECURSIVE children AS(SELECT child_revision_id FROM gnd.revision_member WHERE revision_id=NEW.child_revision_id UNION SELECT m.child_revision_id FROM gnd.revision_member m JOIN children c ON m.revision_id=c.child_revision_id WHERE m.child_revision_id IS NOT NULL) SELECT 1 FROM children WHERE child_revision_id=NEW.revision_id)) THEN
 RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='Explicit membership cycle'; END IF; RETURN NEW; END $$;
DROP TRIGGER IF EXISTS member_cycle_guard ON gnd.revision_member;
CREATE TRIGGER member_cycle_guard BEFORE INSERT ON gnd.revision_member FOR EACH ROW EXECUTE FUNCTION gnd.member_guard();
CREATE OR REPLACE FUNCTION gnd.version(id uuid) RETURNS bigint LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
SELECT coalesce((SELECT row_version FROM gnd.entity e WHERE e.id=$1),(SELECT row_version FROM gnd.candidate c WHERE c.id=$1),(SELECT row_version FROM gnd.withdrawal_case w WHERE w.id=$1),(SELECT row_version FROM gnd.relation r WHERE r.id=$1),(SELECT row_version FROM gnd.occurrence o WHERE o.id=$1),0)$$;
CREATE OR REPLACE FUNCTION gnd.expect(req jsonb,id uuid) RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog AS $$
#variable_conflict use_variable
DECLARE actual bigint:=gnd.version(id); BEGIN
 PERFORM gnd.need(req->'expected_revisions' ? id::text AND (req->'expected_revisions'->>id::text)::bigint=actual,'revision_conflict','Missing or stale expected revision',jsonb_build_object('id',id,'current_revision',actual)); END $$;
CREATE OR REPLACE FUNCTION gnd.versions(req jsonb) RETURNS jsonb LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
SELECT coalesce(jsonb_object_agg(key,gnd.version(key::uuid)),'{}') FROM jsonb_each(req->'expected_revisions')$$;
CREATE OR REPLACE FUNCTION gnd.response(op uuid,status text,data jsonb DEFAULT '{}',revisions jsonb DEFAULT '{}',error jsonb DEFAULT NULL,coverage jsonb DEFAULT '{}') RETURNS jsonb LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
SELECT jsonb_build_object('api_version','gnd.v1','operation_id',op,'status',status,'data',data,'revisions',revisions,'generation',(SELECT generation FROM gnd.catalog_state WHERE singleton),'coverage',coverage,'warnings','[]'::jsonb,'error',error)$$;
CREATE OR REPLACE FUNCTION gnd.envelope(req jsonb,mutation boolean) RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog AS $$
#variable_conflict use_variable
DECLARE k text; v jsonb; BEGIN
 IF jsonb_typeof(req) IS DISTINCT FROM 'object' OR req->>'api_version' IS DISTINCT FROM 'gnd.v1' OR jsonb_typeof(req->'input') IS DISTINCT FROM 'object' OR octet_length(convert_to(gnd.canonical_json(req),'UTF8'))>8192 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Malformed/oversized GND envelope'; END IF;
 IF mutation THEN
 IF (SELECT array_agg(key ORDER BY key) FROM jsonb_object_keys(req) key) IS DISTINCT FROM ARRAY['actor','api_version','expected_revisions','flow_id','input','operation_id']::text[] OR jsonb_typeof(req->'expected_revisions') IS DISTINCT FROM 'object' OR jsonb_typeof(req->'actor') IS DISTINCT FROM 'object' OR (SELECT array_agg(key ORDER BY key) FROM jsonb_object_keys(req->'actor') key) IS DISTINCT FROM ARRAY['basis','id']::text[] OR jsonb_typeof(req->'actor'->'id') IS DISTINCT FROM 'string' OR jsonb_typeof(req->'actor'->'basis') IS DISTINCT FROM 'string' THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Malformed mutation envelope'; END IF;
 PERFORM (req->>'operation_id')::uuid,(req->>'flow_id')::uuid;
 IF req->>'operation_id' IS NULL OR req->>'flow_id' IS NULL THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Missing operation identity'; END IF;
 FOR k,v IN SELECT * FROM jsonb_each(req->'expected_revisions') LOOP PERFORM k::uuid; IF jsonb_typeof(v) IS DISTINCT FROM 'number' OR v::text !~ '^[0-9]+$' THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Invalid expected revision'; END IF; END LOOP;
 ELSE IF (SELECT array_agg(key ORDER BY key) FROM jsonb_object_keys(req) key) IS DISTINCT FROM ARRAY['api_version','input']::text[] THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Malformed read envelope'; END IF; END IF;
 END $$;
CREATE OR REPLACE FUNCTION gnd.typed_value(item uuid,rev uuid,adapter text,field text) RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS $$
#variable_conflict use_variable
DECLARE v jsonb; BEGIN
 CASE adapter
 WHEN 'document.v1' THEN IF field NOT IN ('classification','format') THEN PERFORM gnd.refuse('profile_conflict','Unknown document field'); END IF; SELECT to_jsonb(d)->field INTO v FROM gnd_fixture.document_facts d WHERE item_id=item AND revision_id=rev;
 WHEN 'media.v1' THEN IF field NOT IN ('duration','origin') THEN PERFORM gnd.refuse('profile_conflict','Unknown media field'); END IF; SELECT to_jsonb(d)->field INTO v FROM gnd_fixture.media_facts d WHERE item_id=item AND revision_id=rev;
 ELSE PERFORM gnd.refuse('profile_conflict','Unknown typed adapter'); END CASE; RETURN coalesce(v,'null'); END $$;
CREATE OR REPLACE FUNCTION gnd.value_version(item uuid,rev uuid,adapter text) RETURNS bigint LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
SELECT CASE adapter WHEN 'document.v1' THEN coalesce((SELECT value_version FROM gnd_fixture.document_facts WHERE item_id=item AND revision_id=rev),0) WHEN 'media.v1' THEN coalesce((SELECT value_version FROM gnd_fixture.media_facts WHERE item_id=item AND revision_id=rev),0) ELSE 0 END$$;
CREATE OR REPLACE FUNCTION gnd.assessment_ok(a gnd.assessment,r jsonb) RETURNS boolean LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS $$
#variable_conflict use_variable
DECLARE v jsonb; evaluator text:=r->>'evaluator'; BEGIN
 IF a.work_state<>'completed' OR a.value_identity<>jsonb_build_object('adapter',r->>'adapter','field',r->>'field','adapter_version',1) OR a.value_version<>gnd.value_version(a.item_id,a.revision_id,r->>'adapter') THEN RETURN false; END IF;
 IF coalesce((r->>'evidence_required')::boolean,false) AND (a.evidence='{}' OR a.evidence='[]' OR a.evidence='null') THEN RETURN false; END IF;
 IF a.result='not_applicable' THEN RETURN r->>'applicability'='explicit_reason' AND r->'inapplicability_reasons' ? a.applicability_reason; END IF;
 v:=gnd.typed_value(a.item_id,a.revision_id,r->>'adapter',r->>'field');
 IF a.result='checked_absent' THEN RETURN coalesce((r->>'allow_absence')::boolean,false) AND v='null'; END IF;
 IF a.result<>'value_found' THEN RETURN false; END IF;
 CASE evaluator WHEN 'presence.v1' THEN RETURN v<>'null';
 WHEN 'enum.v1' THEN RETURN r->'values' @> jsonb_build_array(v);
 WHEN 'numeric_range.v1' THEN RETURN jsonb_typeof(v)='number' AND (NOT(r ? 'min') OR (v#>>'{}')::numeric>=(r->>'min')::numeric) AND (NOT(r ? 'max') OR (v#>>'{}')::numeric<=(r->>'max')::numeric);
 WHEN 'human_attestation.v1' THEN RETURN r->'authorized_assessors' ? (a.assessor->>'principal') AND a.evidence NOT IN ('{}'::jsonb,'[]'::jsonb,'null'::jsonb);
 ELSE RETURN false; END CASE; END $$;
CREATE OR REPLACE FUNCTION gnd.requirements_ok(item uuid,rev uuid,ps uuid) RETURNS boolean LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
SELECT EXISTS(SELECT 1 FROM gnd.profile_set WHERE id=ps) AND NOT EXISTS(SELECT 1 FROM gnd.profile_set p CROSS JOIN LATERAL jsonb_array_elements(p.requirements) r WHERE p.id=ps AND (r->>'mandatory')::boolean AND NOT EXISTS(SELECT 1 FROM gnd.assessment a WHERE a.item_id=item AND a.revision_id=rev AND a.profile_set_id=ps AND a.requirement_id=r->>'id' AND a.is_current AND gnd.assessment_ok(a,r)))$$;
CREATE OR REPLACE FUNCTION gnd.relation_applicable(r gnd.relation) RETURNS boolean LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
SELECT NOT EXISTS(SELECT 1 FROM gnd.item WHERE entity_id IN (r.source_id,r.target_id) AND state<>'admitted') AND (r.source_revision_id IS NULL OR EXISTS(SELECT 1 FROM gnd.item WHERE entity_id=r.source_id AND current_revision_id=r.source_revision_id AND state='admitted')) AND (r.target_revision_id IS NULL OR EXISTS(SELECT 1 FROM gnd.item WHERE entity_id=r.target_id AND current_revision_id=r.target_revision_id AND state='admitted'))$$;
INSERT INTO gnd.schema_migration VALUES(2,'gnd.candidate.contract.1',clock_timestamp()) ON CONFLICT DO NOTHING;
COMMIT;

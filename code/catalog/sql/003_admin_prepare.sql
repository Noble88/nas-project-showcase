BEGIN;
CREATE OR REPLACE FUNCTION gnd.record_times(req jsonb,item uuid,rev uuid,assertions jsonb) RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog AS $$
#variable_conflict use_variable
DECLARE a jsonb; parsed date; BEGIN
 PERFORM gnd.need(jsonb_typeof(assertions)='array','transition_not_allowed','content_times must be an array');
 FOR a IN SELECT * FROM jsonb_array_elements(assertions) LOOP
 PERFORM gnd.need(a->>'id' IS NOT NULL AND a->>'precision' IN ('instant','day','month','year') AND length(a->>'original_text')>0 AND coalesce(a->'evidence','{}') NOT IN ('{}'::jsonb,'[]'::jsonb,'null'::jsonb),'transition_not_allowed','Time assertion requires identity, precision, original text and evidence');
 PERFORM gnd.need(NOT EXISTS(SELECT 1 FROM gnd.content_time_assertion t WHERE t.id=(a->>'id')::uuid),'revision_conflict','Time assertion ID already exists');
 IF a->>'timezone_name' IS NOT NULL THEN PERFORM gnd.need(EXISTS(SELECT 1 FROM pg_timezone_names z WHERE z.name=a->>'timezone_name') AND (a->>'timezone_name'='UTC' OR a->>'timezone_name' LIKE '%/%'),'transition_not_allowed','Use a named timezone, not a fixed seasonal abbreviation'); END IF;
 IF a->>'precision'='instant' THEN PERFORM gnd.need(a->>'timezone_name' IS NOT NULL AND a->>'exact_instant' ~ '(Z|[+-][0-9]{2}:[0-9]{2})$','transition_not_allowed','Exact instant requires explicit offset and named zone');
 ELSE PERFORM gnd.need(a->>'exact_instant' IS NULL,'transition_not_allowed','Day/month/year precision is not an exact instant');
 CASE a->>'precision' WHEN 'day' THEN PERFORM gnd.need(a->>'original_text' ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$','transition_not_allowed','Day precision requires YYYY-MM-DD'); parsed:=(a->>'original_text')::date;
 WHEN 'month' THEN PERFORM gnd.need(a->>'original_text' ~ '^[0-9]{4}-[0-9]{2}$','transition_not_allowed','Month precision requires YYYY-MM'); parsed:=((a->>'original_text')||'-01')::date;
 WHEN 'year' THEN PERFORM gnd.need(a->>'original_text' ~ '^[0-9]{4}$','transition_not_allowed','Year precision requires YYYY'); parsed:=((a->>'original_text')||'-01-01')::date; END CASE; END IF;
 IF a->>'supersedes_id' IS NOT NULL THEN PERFORM gnd.need(EXISTS(SELECT 1 FROM gnd.content_time_assertion t WHERE t.id=(a->>'supersedes_id')::uuid AND t.item_id=item AND t.revision_id=rev) AND NOT EXISTS(SELECT 1 FROM gnd.content_time_assertion t WHERE t.supersedes_id=(a->>'supersedes_id')::uuid),'revision_conflict','Correction must supersede one current assertion of this revision'); END IF;
 INSERT INTO gnd.content_time_assertion(id,item_id,revision_id,precision,original_text,timezone_name,timezone_assumption,exact_instant,evidence,supersedes_id,operation_id)
 VALUES((a->>'id')::uuid,item,rev,a->>'precision',a->>'original_text',a->>'timezone_name',a->>'timezone_assumption',(a->>'exact_instant')::timestamptz,a->'evidence',(a->>'supersedes_id')::uuid,(req->>'operation_id')::uuid);
 END LOOP; END $$;
CREATE OR REPLACE FUNCTION gnd.record_assessment(req jsonb,a jsonb,item uuid,rev uuid,ps uuid) RETURNS uuid LANGUAGE plpgsql SET search_path=pg_catalog AS $$
#variable_conflict use_variable
DECLARE r jsonb; old uuid; aid uuid:=(a->>'id')::uuid; BEGIN
 SELECT x INTO r FROM gnd.profile_set p CROSS JOIN LATERAL jsonb_array_elements(p.requirements) x WHERE p.id=ps AND x->>'id'=a->>'requirement_id';
 PERFORM gnd.need(r IS NOT NULL,'profile_conflict','Unknown pinned requirement');
 SELECT id INTO old FROM gnd.assessment WHERE item_id=item AND revision_id=rev AND profile_set_id=ps AND requirement_id=a->>'requirement_id' AND is_current;
 PERFORM gnd.need((a->>'expected_current_id')::uuid IS NOT DISTINCT FROM old,'revision_conflict','Assessment selection changed',jsonb_build_object('current_id',old));
 PERFORM gnd.need(aid IS NOT NULL AND NOT EXISTS(SELECT 1 FROM gnd.assessment WHERE id=aid),'revision_conflict','Assessment ID exists or absent');
 PERFORM gnd.need(a->>'work_state' IN ('not_started','in_progress','completed','blocked','deferred','unobtainable') AND ((a->>'work_state'='completed' AND a->>'result' IN ('value_found','checked_absent','not_applicable')) OR (a->>'work_state'<>'completed' AND a->>'result' IS NULL)),'transition_not_allowed','Invalid assessment work/result state');
 IF a->>'result'='checked_absent' THEN PERFORM gnd.need((r->>'allow_absence')::boolean,'mandatory_requirement_unsatisfied','Absence not permitted'); END IF;
 IF a->>'result'='not_applicable' THEN PERFORM gnd.need(r->>'applicability'='explicit_reason' AND r->'inapplicability_reasons' ? (a->>'applicability_reason'),'mandatory_requirement_unsatisfied','Unsupported inapplicability reason'); END IF;
 IF a->>'work_state'='completed' AND (r->>'evidence_required')::boolean THEN PERFORM gnd.need(coalesce(a->'evidence','{}') NOT IN ('{}'::jsonb,'[]'::jsonb,'null'::jsonb),'mandatory_requirement_unsatisfied','Assessment requires evidence'); END IF;
 IF r->>'evaluator'='human_attestation.v1' AND a->>'work_state'='completed' THEN PERFORM gnd.need(r->'authorized_assessors' ? session_user::text,'mandatory_requirement_unsatisfied','Authenticated assessor is not allowlisted'); END IF;
 UPDATE gnd.assessment SET is_current=false WHERE id=old;
 INSERT INTO gnd.assessment(id,item_id,revision_id,profile_set_id,requirement_id,work_state,result,applicability_reason,evidence,assessor,operation_id,value_identity,value_version)
 VALUES(aid,item,rev,ps,a->>'requirement_id',a->>'work_state',a->>'result',a->>'applicability_reason',coalesce(a->'evidence','{}'),req->'actor'||jsonb_build_object('principal',session_user),(req->>'operation_id')::uuid,jsonb_build_object('adapter',r->>'adapter','field',r->>'field','adapter_version',1),gnd.value_version(item,rev,r->>'adapter'));
 RETURN aid; END $$;
CREATE OR REPLACE FUNCTION gnd.set_typed(item uuid,rev uuid,v jsonb,amend boolean DEFAULT false) RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog AS $$
#variable_conflict use_variable
DECLARE adapter text; value jsonb; BEGIN
 PERFORM gnd.need(jsonb_typeof(v)='object','profile_conflict','typed_values must be an object');
 FOR adapter,value IN SELECT * FROM jsonb_each(v) LOOP
 PERFORM gnd.need(jsonb_typeof(value)='object','profile_conflict','Typed adapter values must be an object');
 CASE adapter
 WHEN 'document.v1' THEN
 PERFORM gnd.need(NOT EXISTS(SELECT 1 FROM jsonb_object_keys(value) k WHERE k NOT IN ('classification','format')) AND NOT EXISTS(SELECT 1 FROM jsonb_each(value) f WHERE jsonb_typeof(f.value) NOT IN ('string','null')),'profile_conflict','Unknown/invalid document field: strings or null required');
 INSERT INTO gnd_fixture.document_facts(item_id,revision_id,classification,format) VALUES(item,rev,value->>'classification',value->>'format')
 ON CONFLICT(item_id,revision_id) DO UPDATE SET classification=CASE WHEN value ? 'classification' THEN EXCLUDED.classification ELSE gnd_fixture.document_facts.classification END,format=CASE WHEN value ? 'format' THEN EXCLUDED.format ELSE gnd_fixture.document_facts.format END,value_version=gnd_fixture.document_facts.value_version+1;
 WHEN 'media.v1' THEN
 PERFORM gnd.need(NOT EXISTS(SELECT 1 FROM jsonb_object_keys(value) k WHERE k NOT IN ('duration','origin')) AND (NOT(value ? 'origin') OR jsonb_typeof(value->'origin') IN ('string','null')) AND (NOT(value ? 'duration') OR value->>'duration' IS NULL OR value->>'duration' ~ '^[0-9]+(\.[0-9]+)?$'),'profile_conflict','Unknown/invalid media field');
 INSERT INTO gnd_fixture.media_facts(item_id,revision_id,duration,origin) VALUES(item,rev,(value->>'duration')::numeric,value->>'origin')
 ON CONFLICT(item_id,revision_id) DO UPDATE SET duration=CASE WHEN value ? 'duration' THEN EXCLUDED.duration ELSE gnd_fixture.media_facts.duration END,origin=CASE WHEN value ? 'origin' THEN EXCLUDED.origin ELSE gnd_fixture.media_facts.origin END,value_version=gnd_fixture.media_facts.value_version+1;
 ELSE PERFORM gnd.refuse('profile_conflict','Unregistered typed adapter'); END CASE;
 END LOOP; END $$;
CREATE OR REPLACE FUNCTION gnd.admin_apply(action text,req jsonb) RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
#variable_conflict use_variable
DECLARE i jsonb:=req->'input'; id uuid; old gnd.profile_version; d jsonb; p jsonb; r jsonb; r_old jsonb; requirements jsonb:='[]'; members jsonb; ps uuid; seen text[]:=ARRAY[]::text[];
 m jsonb; c gnd.candidate; env gnd.environment; itemid uuid; revid uuid; rep uuid; cid uuid; digest text; count_members integer; paths text[]:=ARRAY[]::text[]; keys text[]:=ARRAY[]::text[]; path text; a jsonb; previous gnd.item; target uuid;
BEGIN
 CASE action
 WHEN 'profile.register' THEN
 id:=(i->>'profile_id')::uuid; d:=i->'definition';
 PERFORM gnd.need(id IS NOT NULL AND (i->>'version')::integer>0 AND length(i->>'owner_key')>0 AND jsonb_typeof(d)='object' AND jsonb_typeof(d->'requirements')='array','profile_conflict','Invalid profile definition');
 FOR r IN SELECT * FROM jsonb_array_elements(d->'requirements') LOOP
 PERFORM gnd.need(length(r->>'id')>0 AND NOT(r->>'id'=ANY(seen)) AND r->>'evaluator' IN ('presence.v1','numeric_range.v1','enum.v1','human_attestation.v1') AND r->>'adapter' IN ('document.v1','media.v1') AND (r->>'adapter_version')::integer=1 AND jsonb_typeof(r->'mandatory')='boolean' AND jsonb_typeof(r->'allow_absence')='boolean' AND jsonb_typeof(r->'evidence_required')='boolean' AND r->>'applicability' IN ('always','explicit_reason') AND jsonb_typeof(r->'inapplicability_reasons')='array','profile_conflict','Unsupported or ambiguous requirement',r);
 PERFORM gnd.need((r->>'adapter'='document.v1' AND r->>'field' IN ('classification','format')) OR (r->>'adapter'='media.v1' AND r->>'field' IN ('duration','origin')),'profile_conflict','Unregistered typed field');
 IF r->>'evaluator'='enum.v1' THEN PERFORM gnd.need(jsonb_typeof(r->'values')='array' AND jsonb_array_length(r->'values')>0,'profile_conflict','Enum requires allowed values'); END IF;
 IF r->>'evaluator'='numeric_range.v1' THEN PERFORM gnd.need(r->>'adapter'='media.v1' AND r->>'field'='duration' AND (r ? 'min' OR r ? 'max') AND (NOT(r ? 'min') OR r->>'min' ~ '^-?[0-9]+(\.[0-9]+)?$') AND (NOT(r ? 'max') OR r->>'max' ~ '^-?[0-9]+(\.[0-9]+)?$'),'profile_conflict','Numeric evaluator requires numeric bounds'); IF r ? 'min' AND r ? 'max' THEN PERFORM gnd.need((r->>'min')::numeric<=(r->>'max')::numeric,'profile_conflict','Reversed numeric range'); END IF; END IF;
 IF r->>'evaluator'='human_attestation.v1' THEN PERFORM gnd.need(jsonb_typeof(r->'authorized_assessors')='array' AND jsonb_array_length(r->'authorized_assessors')>0 AND (r->>'evidence_required')::boolean,'profile_conflict','Attestation needs authenticated principals and evidence'); END IF;
 seen:=array_append(seen,r->>'id'); END LOOP;
 SELECT * INTO old FROM gnd.profile_version WHERE profile_id=id AND version=(i->>'version')::integer;
 PERFORM gnd.need(old.profile_id IS NULL OR (old.definition=d AND old.owner_key=i->>'owner_key'),'profile_conflict','Immutable profile identity reused');
 IF old.profile_id IS NULL THEN INSERT INTO gnd.profile_version VALUES(id,(i->>'version')::integer,i->>'owner_key',d,gnd.digest_json(d)); END IF;
 ps:=(i->>'profile_set_id')::uuid; members:=i->'members';
 PERFORM gnd.need(ps IS NOT NULL AND jsonb_typeof(members)='array' AND jsonb_array_length(members)>0,'profile_conflict','Explicit nonempty profile composition required');
 seen:=ARRAY[]::text[];
 FOR p IN SELECT * FROM jsonb_array_elements(members) LOOP
 PERFORM gnd.need(NOT(p->>'profile_id'=ANY(seen)),'profile_conflict','Duplicate profile in set'); seen:=array_append(seen,p->>'profile_id');
 SELECT definition INTO d FROM gnd.profile_version WHERE profile_id=(p->>'profile_id')::uuid AND version=(p->>'version')::integer;
 PERFORM gnd.need(d IS NOT NULL,'profile_conflict','Unknown exact profile version');
 FOR r IN SELECT * FROM jsonb_array_elements(d->'requirements') LOOP
 SELECT x INTO r_old FROM jsonb_array_elements(requirements) x WHERE x->>'id'=r->>'id';
 PERFORM gnd.need(r_old IS NULL OR r_old=r,'profile_conflict','Conflicting stable requirement definition',jsonb_build_object('requirement_id',r->>'id'));
 IF r_old IS NULL THEN requirements:=requirements||jsonb_build_array(r); END IF;
 END LOOP; END LOOP;
 SELECT coalesce(jsonb_agg(x ORDER BY x->>'id'),'[]') INTO requirements FROM jsonb_array_elements(requirements) x;
 SELECT jsonb_agg(x ORDER BY x->>'profile_id',(x->>'version')::integer) INTO members FROM jsonb_array_elements(members) x;
 PERFORM gnd.need(NOT EXISTS(SELECT 1 FROM gnd.profile_set WHERE gnd.profile_set.id=ps AND (gnd.profile_set.members<>members OR gnd.profile_set.requirements<>requirements)),'profile_conflict','Immutable profile set identity reused');
 IF NOT EXISTS(SELECT 1 FROM gnd.profile_set WHERE gnd.profile_set.id=ps) THEN
 INSERT INTO gnd.profile_set VALUES(ps,members,requirements,gnd.digest_json(jsonb_build_object('members',members,'requirements',requirements)));
 INSERT INTO gnd.profile_set_member SELECT ps,(x->>'profile_id')::uuid,(x->>'version')::integer FROM jsonb_array_elements(members) x; END IF;
 RETURN jsonb_build_object('profile_id',id,'profile_set_id',ps);
 WHEN 'organization.record','environment.configure','reference.record' THEN
 id:=(i->>'id')::uuid; PERFORM gnd.expect(req,id);
 PERFORM gnd.need(length(i->>'name')>0 AND length(i->>'owner_key')>0,'transition_not_allowed','Name and owner are required');
 IF i->>'parent_id' IS NOT NULL THEN PERFORM gnd.need(EXISTS(SELECT 1 FROM gnd.entity WHERE gnd.entity.id=(i->>'parent_id')::uuid AND kind IN ('organization','environment')),'invalid_endpoint','Parent is not an organization/environment');
 PERFORM gnd.need(NOT EXISTS(WITH RECURSIVE parent AS(SELECT e.id,e.parent_id FROM gnd.entity e WHERE e.id=(i->>'parent_id')::uuid UNION SELECT e.id,e.parent_id FROM gnd.entity e JOIN parent p ON e.id=p.parent_id) SELECT 1 FROM parent WHERE parent.id=id),'invalid_endpoint','Containment cycle'); END IF;
 PERFORM gnd.need(NOT EXISTS(SELECT 1 FROM gnd.entity e WHERE e.id=id AND kind<>CASE action WHEN 'organization.record' THEN 'organization' WHEN 'environment.configure' THEN 'environment' ELSE 'reference' END),'invalid_endpoint','Identity kind cannot change');
 IF action='environment.configure' THEN ps:=(i->>'profile_set_id')::uuid; PERFORM gnd.need(EXISTS(SELECT 1 FROM gnd.profile_set WHERE gnd.profile_set.id=ps),'profile_conflict','Unknown profile set'); END IF;
 IF action='reference.record' THEN PERFORM gnd.need(i->'facts'->>'reference_kind' IN ('person','url','external_identifier') AND jsonb_typeof(i->'evidence') IN ('object','array'),'invalid_endpoint','Typed reference facts and evidence required'); END IF;
 INSERT INTO gnd.entity(id,kind,name,owner_key,parent_id,facts) VALUES(id,CASE action WHEN 'organization.record' THEN 'organization' WHEN 'environment.configure' THEN 'environment' ELSE 'reference' END,i->>'name',i->>'owner_key',(i->>'parent_id')::uuid,CASE WHEN action='reference.record' THEN jsonb_build_object('reference',i->'facts','evidence',i->'evidence') ELSE '{}' END)
 ON CONFLICT ON CONSTRAINT entity_pkey DO UPDATE SET name=EXCLUDED.name,owner_key=EXCLUDED.owner_key,parent_id=EXCLUDED.parent_id,facts=EXCLUDED.facts,row_version=gnd.entity.row_version+1;
 IF action='environment.configure' THEN INSERT INTO gnd.environment VALUES(id,ps,gnd.version(id)) ON CONFLICT(entity_id) DO UPDATE SET profile_set_id=EXCLUDED.profile_set_id,row_version=EXCLUDED.row_version; END IF;
 RETURN jsonb_build_object('id',id);
 WHEN 'candidate.prepare' THEN
 m:=i->'manifest'; cid:=(m->>'candidate_id')::uuid; itemid:=(m->>'item_id')::uuid; revid:=(m->>'revision_id')::uuid; ps:=(m->>'profile_set_id')::uuid;
 PERFORM gnd.expect(req,cid); PERFORM gnd.expect(req,itemid); PERFORM gnd.expect(req,(m->>'environment_id')::uuid);
 PERFORM gnd.need(m->>'format'='gnd.manifest.v1' AND m->>'flow_id'=req->>'flow_id' AND jsonb_typeof(m->'members')='array' AND jsonb_array_length(m->'members') BETWEEN 1 AND 256,'manifest_mismatch','Invalid manifest identity/member bounds');
 digest:=gnd.digest_json(m); PERFORM gnd.need(digest=i->>'manifest_sha256','manifest_mismatch','Canonical manifest digest mismatch');
 PERFORM gnd.need(NOT EXISTS(SELECT 1 FROM gnd.candidate WHERE gnd.candidate.id=cid) AND NOT EXISTS(SELECT 1 FROM gnd.content_revision WHERE gnd.content_revision.id=revid),'revision_conflict','Candidate/revision identity already exists');
 SELECT * INTO env FROM gnd.environment WHERE entity_id=(m->>'environment_id')::uuid;
 PERFORM gnd.need(env.profile_set_id=ps,'profile_conflict','Manifest must pin current selected environment profile');
 SELECT * INTO previous FROM gnd.item WHERE entity_id=itemid;
 PERFORM gnd.need(previous.entity_id IS NULL OR (previous.state='withdrawn' AND previous.environment_id=env.entity_id AND previous.kind=i->>'kind'),'transition_not_allowed','New candidate requires absent or withdrawn same-kind item');
 PERFORM gnd.need(i->>'kind' IN ('file','directory','shortcut') AND length(i->>'name')>0 AND length(i->>'owner_key')>0,'manifest_mismatch','Invalid proposed identity');
 IF previous.entity_id IS NULL THEN
 INSERT INTO gnd.entity(id,kind,name,owner_key,parent_id) VALUES(itemid,'item',i->>'name',i->>'owner_key',env.entity_id);
 INSERT INTO gnd.item(entity_id,kind,environment_id,state,admission_profile_set_id) VALUES(itemid,i->>'kind',env.entity_id,'preparing',ps);
 END IF;
 INSERT INTO gnd.content_revision(id,item_id,revision_no,manifest_digest,creating_operation) VALUES(revid,itemid,coalesce((SELECT max(revision_no)+1 FROM gnd.content_revision WHERE item_id=itemid),1),digest,(req->>'operation_id')::uuid);
 FOR p IN SELECT * FROM jsonb_array_elements(m->'members') LOOP
 PERFORM gnd.need(length(p->>'key')>0 AND NOT(p->>'key'=ANY(keys)) AND p->>'kind' IN ('file','directory','shortcut') AND jsonb_typeof(p->'required')='boolean','manifest_mismatch','Invalid/duplicate member'); keys:=array_append(keys,p->>'key');
 PERFORM gnd.need((SELECT array_agg(key ORDER BY key) FROM jsonb_object_keys(p->'destination') key)=ARRAY['relative_path','root_id']::text[] AND (SELECT array_agg(key ORDER BY key) FROM jsonb_object_keys(p->'source') key)=ARRAY['relative_path','root_id']::text[] AND length(p->'source'->>'root_id')>0 AND length(p->'destination'->>'root_id')>0,'manifest_mismatch','Root-qualified locators required');
 PERFORM gnd.path_key(p->'source'->>'relative_path'); path:=p->'destination'->>'root_id'||':'||gnd.path_key(p->'destination'->>'relative_path');
 PERFORM gnd.need(NOT(path=ANY(paths)) AND NOT EXISTS(SELECT 1 FROM gnd.occurrence o WHERE o.root_id=p->'destination'->>'root_id' AND o.path_key=gnd.path_key(p->'destination'->>'relative_path') AND o.state IN ('pending','published')) AND NOT EXISTS(SELECT 1 FROM gnd.path_lease l WHERE l.root_id=p->'destination'->>'root_id' AND l.path_key=gnd.path_key(p->'destination'->>'relative_path')),'shared_reference_conflict','Destination occupied or leased'); paths:=array_append(paths,path);
 rep:=NULL; target:=NULL;
 IF p->>'kind'='file' THEN
 PERFORM gnd.need(p->>'sha256' ~ '^[0-9a-f]{64}$' AND p->>'byte_length' ~ '^[0-9]+$','manifest_mismatch','File digest/size invalid');
 SELECT gnd.representation.id INTO rep FROM gnd.representation WHERE sha256=p->>'sha256' AND byte_length=(p->>'byte_length')::bigint;
 IF rep IS NULL THEN rep:=gen_random_uuid(); INSERT INTO gnd.representation VALUES(rep,p->>'sha256',(p->>'byte_length')::bigint,coalesce(p->>'media_type','application/octet-stream')); END IF;
 ELSIF p->>'kind'='directory' THEN
 PERFORM gnd.need(EXISTS(SELECT 1 FROM gnd.item it WHERE it.entity_id=(p->>'child_item_id')::uuid AND ((it.current_revision_id=(p->>'child_revision_id')::uuid AND it.state='admitted') OR EXISTS(SELECT 1 FROM gnd.candidate cc WHERE cc.item_id=it.entity_id AND cc.revision_id=(p->>'child_revision_id')::uuid AND cc.flow_id=(req->>'flow_id')::uuid AND cc.state IN ('sealed','placed')))) AND NOT EXISTS(SELECT 1 FROM gnd.occurrence o JOIN gnd.path_lease l ON l.occurrence_id=o.id WHERE o.revision_id=(p->>'child_revision_id')::uuid),'invalid_endpoint','Child must be current admitted and unleased');
 ELSE target:=(p->>'shortcut_target_id')::uuid; PERFORM gnd.need(EXISTS(SELECT 1 FROM gnd.entity WHERE gnd.entity.id=target),'invalid_endpoint','Explicit shortcut target required'); END IF;
 INSERT INTO gnd.revision_member VALUES(revid,p->>'key',p->>'kind',rep,(p->>'child_item_id')::uuid,(p->>'child_revision_id')::uuid,target,(p->>'required')::boolean);
 INSERT INTO gnd.occurrence(id,revision_id,member_key,root_id,relative_path,path_key,state) VALUES(gen_random_uuid(),revid,p->>'key',p->'destination'->>'root_id',p->'destination'->>'relative_path',gnd.path_key(p->'destination'->>'relative_path'),'pending');
 END LOOP;
 IF i->>'kind'='file' THEN PERFORM gnd.need(jsonb_array_length(m->'members')=1 AND m->'members'->0->>'kind'='file','manifest_mismatch','File needs exactly one primary byte member'); END IF;
 IF i->>'kind'='shortcut' THEN PERFORM gnd.need(jsonb_array_length(m->'members')=1 AND m->'members'->0->>'kind'='shortcut','manifest_mismatch','Shortcut needs exactly one explicit target'); END IF;
 PERFORM gnd.set_typed(itemid,revid,coalesce(i->'typed_values','{}'));
 PERFORM gnd.record_times(req,itemid,revid,coalesce(i->'content_times','[]'));
 FOR a IN SELECT * FROM jsonb_array_elements(coalesce(i->'assessments','[]')) LOOP PERFORM gnd.record_assessment(req,a,itemid,revid,ps); END LOOP;
 INSERT INTO gnd.candidate VALUES(cid,(req->>'flow_id')::uuid,itemid,revid,m,digest,req->'expected_revisions','sealed',1);
 RETURN jsonb_build_object('candidate_id',cid,'item_id',itemid,'revision_id',revid,'manifest_sha256',digest,'state','sealed');
 WHEN 'candidate.abandon' THEN
 id:=(i->>'candidate_id')::uuid; PERFORM gnd.expect(req,id); SELECT * INTO c FROM gnd.candidate WHERE gnd.candidate.id=id;
 PERFORM gnd.need(c.state IN ('sealed','placed') AND c.flow_id=(req->>'flow_id')::uuid AND length(i->>'reason')>0,'transition_not_allowed','Candidate cannot be abandoned');
 UPDATE gnd.candidate SET state='abandoned',row_version=row_version+1 WHERE gnd.candidate.id=id;
 -- Pending paths remain protected until explicit file-owner reconciliation; no cleanup implied.
 RETURN jsonb_build_object('candidate_id',id,'state','abandoned','reservation_disposition','pending_reconciliation');
 ELSE PERFORM gnd.refuse('transition_not_allowed','Unknown administrative action'); END CASE;
 END $$;
INSERT INTO gnd.schema_migration VALUES(3,'gnd.candidate.contract.1',clock_timestamp()) ON CONFLICT DO NOTHING;
COMMIT;

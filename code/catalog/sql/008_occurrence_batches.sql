-- Additive first-pass placement batches. Migrations 001--007 remain immutable.
BEGIN;
ALTER TABLE gnd.candidate ADD COLUMN purpose text NOT NULL DEFAULT 'admission'
 CHECK(purpose IN ('admission','occurrence'));
ALTER TABLE gnd.candidate DROP CONSTRAINT candidate_revision_id_key;
CREATE UNIQUE INDEX candidate_admission_revision ON gnd.candidate(revision_id) WHERE purpose='admission';
ALTER TABLE gnd.candidate ADD CONSTRAINT candidate_identity_revision UNIQUE(id,revision_id);
ALTER TABLE gnd.occurrence ADD COLUMN candidate_id uuid;
UPDATE gnd.occurrence o SET candidate_id=c.id FROM gnd.candidate c WHERE c.revision_id=o.revision_id;
ALTER TABLE gnd.occurrence ALTER COLUMN candidate_id SET NOT NULL;
ALTER TABLE gnd.occurrence ADD CONSTRAINT occurrence_batch_revision_fk
 FOREIGN KEY(candidate_id,revision_id) REFERENCES gnd.candidate(id,revision_id) DEFERRABLE INITIALLY DEFERRED;
CREATE INDEX occurrence_batch ON gnd.occurrence(candidate_id,state);

CREATE OR REPLACE FUNCTION gnd.published_batches(items uuid[]) RETURNS jsonb LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
 SELECT coalesce(jsonb_agg(jsonb_build_object('candidate_id',c.id,'item_id',c.item_id,'revision_id',c.revision_id,
 'manifest_sha256',c.manifest_digest,'occurrence_ids',(SELECT jsonb_agg(o.id ORDER BY o.id) FROM gnd.occurrence o WHERE o.candidate_id=c.id AND o.state='published')) ORDER BY c.id),'[]')
 FROM gnd.candidate c JOIN gnd.item it ON it.entity_id=c.item_id AND it.current_revision_id=c.revision_id
 WHERE c.item_id=ANY(items) AND c.state='published' AND EXISTS(SELECT 1 FROM gnd.occurrence o WHERE o.candidate_id=c.id AND o.state='published')$$;

CREATE OR REPLACE FUNCTION gnd.occurrence_capacity(req jsonb,itemid uuid,proposed jsonb DEFAULT NULL) RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog AS $$
#variable_conflict use_variable
DECLARE manifests jsonb; batch jsonb; known_receipt jsonb; batch_count integer; completion jsonb; affected uuid[]; expected jsonb; BEGIN
 -- Check known mandatory byte counts, not guessed limits on unknown future
-- actor, copy-destination, evidence or capability fields. Exact actual full
-- envelopes are checked at their own boundaries before their effects.
 WITH RECURSIVE holders(item_id) AS(SELECT itemid UNION SELECT revision.item_id FROM holders h
 JOIN gnd.revision_member member ON member.child_item_id=h.item_id AND member.required
 JOIN gnd.content_revision revision ON revision.id=member.revision_id JOIN gnd.item holder ON holder.entity_id=revision.item_id
 AND holder.current_revision_id=revision.id AND holder.state='admitted')
 SELECT array_agg(holders.item_id ORDER BY holders.item_id) INTO affected FROM holders;
 SELECT coalesce(jsonb_agg(c.manifest),'[]') INTO manifests FROM gnd.candidate c JOIN gnd.item it ON it.entity_id=c.item_id AND it.current_revision_id=c.revision_id
 WHERE c.item_id=ANY(affected) AND (c.state IN ('sealed','placed') OR c.state='published'
 AND EXISTS(SELECT 1 FROM gnd.occurrence active_occurrence WHERE active_occurrence.candidate_id=c.id AND active_occurrence.state='published'));
 IF proposed IS NOT NULL THEN manifests:=manifests||jsonb_build_array(proposed); END IF;
 FOR batch IN SELECT value FROM jsonb_array_elements(manifests) LOOP
 known_receipt:=jsonb_build_object('receipt',jsonb_build_object('format','gnd.file-receipt.v1',
 'receipt_id','00000000-0000-0000-0000-000000000000','candidate_id',batch->>'candidate_id','flow_id',req->>'flow_id',
 'manifest_sha256',repeat('0',64),'reservation_id','00000000-0000-0000-0000-000000000000','reservation_generation',1,'state','withdrawn',
 'evidence_sha256',repeat('0',64),'members',(SELECT jsonb_agg(jsonb_build_object('key',m.value->>'key','outcome','complete',
 'copy_verified',true,'disposition','removed','occurrence_id','00000000-0000-0000-0000-000000000000','occurrence_version',1)
 ||CASE WHEN m.value->>'kind'='file' THEN jsonb_build_object('sha256',m.value->>'sha256','byte_length',m.value->'byte_length') ELSE '{}'::jsonb END)
 FROM jsonb_array_elements(batch->'members') m(value))),
 'provenance',jsonb_build_object('case_id','00000000-0000-0000-0000-000000000000','original_manifest_sha256',repeat('0',64),
 'withdrawal_manifest',jsonb_set(batch,'{members}',(SELECT jsonb_agg((m.value-'source'-'destination')||jsonb_build_object('source',m.value->'destination',
 'destination',jsonb_build_object('root_id','','relative_path',''))) FROM jsonb_array_elements(batch->'members') m(value)))));
 PERFORM gnd.need(octet_length(convert_to(gnd.canonical_json(known_receipt),'UTF8'))<=8192,
 'transition_not_allowed','Known mandatory withdrawal receipt fields exceed SQL request capacity');
 END LOOP;
 batch_count:=jsonb_array_length(manifests);
 SELECT jsonb_object_agg(a.item_id::text,9223372036854775807) INTO expected FROM unnest(affected) AS a(item_id);
 expected:=expected||jsonb_build_object('00000000-0000-0000-0000-000000000000',9223372036854775807);
 completion:=jsonb_build_object('api_version','gnd.v1','operation_id','00000000-0000-0000-0000-000000000000','flow_id',req->>'flow_id',
 'actor',req->'actor','expected_revisions',expected,
 'input',jsonb_build_object('case_id','00000000-0000-0000-0000-000000000000','receipt_ids',(SELECT coalesce(jsonb_agg('00000000-0000-0000-0000-000000000000'::text),'[]') FROM generate_series(1,batch_count))));
 PERFORM gnd.need(octet_length(convert_to(gnd.canonical_json(completion),'UTF8'))<=8192,'transition_not_allowed','Placement set exceeds bounded withdrawal completion capacity');
END $$;

CREATE OR REPLACE FUNCTION gnd.occurrence_prepare(req jsonb) RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
#variable_conflict use_variable
DECLARE payload jsonb:=req->'input'; manifest jsonb:=payload->'manifest'; proposed uuid:=(manifest->>'candidate_id')::uuid;
 itemid uuid:=(manifest->>'item_id')::uuid; revision uuid:=(manifest->>'revision_id')::uuid; it gnd.item;
 member jsonb; rm gnd.revision_member; representation gnd.representation; source_row gnd.occurrence; keys text[]:=ARRAY[]::text[];
 paths text[]:=ARRAY[]::text[]; normalized text; digest text; BEGIN
 PERFORM gnd.need((SELECT array_agg(k ORDER BY k) FROM jsonb_object_keys(payload) k)=ARRAY['manifest','manifest_sha256']::text[],
 'manifest_mismatch','Occurrence prepare accepts only a full manifest and digest');
 PERFORM gnd.expect(req,proposed); PERFORM gnd.expect(req,itemid); PERFORM gnd.expect(req,(manifest->>'environment_id')::uuid);
 SELECT * INTO it FROM gnd.item WHERE entity_id=itemid;
 PERFORM gnd.need(it.state='admitted' AND it.current_revision_id=revision AND it.environment_id=(manifest->>'environment_id')::uuid
 AND it.admission_profile_set_id=(manifest->>'profile_set_id')::uuid,'invalid_endpoint','Extra placement requires current admitted revision and its pinned admission profile');
 PERFORM gnd.need(manifest->>'format'='gnd.manifest.v1' AND manifest->>'flow_id'=req->>'flow_id'
 AND jsonb_typeof(manifest->'members')='array' AND jsonb_array_length(manifest->'members') BETWEEN 1 AND 256
 AND jsonb_array_length(manifest->'members')=(SELECT count(*) FROM gnd.revision_member WHERE revision_id=revision),
 'manifest_mismatch','Extra placement must enumerate the complete exact revision membership');
 digest:=gnd.digest_json(manifest);
 PERFORM gnd.need(digest=payload->>'manifest_sha256' AND gnd.version(proposed)=0 AND NOT EXISTS(SELECT 1 FROM gnd.candidate WHERE id=proposed),'manifest_mismatch','Candidate identity occupied or manifest digest differs');
 PERFORM gnd.occurrence_capacity(req,itemid,manifest);
 INSERT INTO gnd.candidate(id,flow_id,item_id,revision_id,manifest,manifest_digest,expected_revisions,state,purpose)
 VALUES(proposed,(req->>'flow_id')::uuid,itemid,revision,manifest,digest,req->'expected_revisions','sealed','occurrence');
 FOR member IN SELECT value FROM jsonb_array_elements(manifest->'members') LOOP
 PERFORM gnd.need(length(member->>'key')>0 AND NOT(member->>'key'=ANY(keys)),'manifest_mismatch','Duplicate or absent occurrence member'); keys:=array_append(keys,member->>'key');
 SELECT * INTO rm FROM gnd.revision_member WHERE revision_id=revision AND member_key=member->>'key';
 PERFORM gnd.need(rm.revision_id IS NOT NULL AND member->>'kind'=rm.kind AND member->'required'=to_jsonb(rm.required),'manifest_mismatch','Member kind/required differs from pinned revision');
 IF rm.kind='file' THEN
 SELECT * INTO representation FROM gnd.representation WHERE id=rm.representation_id;
 PERFORM gnd.need(member->>'sha256'=representation.sha256 AND (member->>'byte_length')::bigint=representation.byte_length,'manifest_mismatch','Extra occurrence cannot change bytes');
 ELSIF rm.kind='directory' THEN
 PERFORM gnd.need((member->>'child_item_id')::uuid=rm.child_item_id AND (member->>'child_revision_id')::uuid=rm.child_revision_id,'manifest_mismatch','Extra occurrence cannot change child revision');
 ELSE PERFORM gnd.need((member->>'shortcut_target_id')::uuid=rm.shortcut_target_id,'manifest_mismatch','Extra occurrence cannot change shortcut identity'); END IF;
 PERFORM gnd.expect(req,(member->>'source_occurrence_id')::uuid);
 SELECT * INTO source_row FROM gnd.occurrence WHERE id=(member->>'source_occurrence_id')::uuid;
 PERFORM gnd.need(source_row.revision_id=revision AND source_row.member_key=rm.member_key AND source_row.state='published'
 AND source_row.row_version=(member->>'source_occurrence_version')::bigint
 AND EXISTS(SELECT 1 FROM gnd.candidate c WHERE c.id=source_row.candidate_id AND c.state='published')
 AND NOT EXISTS(SELECT 1 FROM gnd.path_lease l WHERE l.occurrence_id=source_row.id)
 AND member->'source'=jsonb_build_object('root_id',source_row.root_id,'relative_path',source_row.relative_path),
 'placement_unverified','Source must be the exact published current unleased occurrence/version');
 PERFORM gnd.need((SELECT array_agg(k ORDER BY k) FROM jsonb_object_keys(member->'destination') k)=ARRAY['relative_path','root_id']::text[]
 AND length(member->'destination'->>'root_id')>0,'manifest_mismatch','Destination must be root-qualified');
 normalized:=member->'destination'->>'root_id'||':'||gnd.path_key(member->'destination'->>'relative_path');
 PERFORM gnd.need(NOT(normalized=ANY(paths)) AND NOT EXISTS(SELECT 1 FROM gnd.occurrence o WHERE o.root_id=member->'destination'->>'root_id'
 AND o.path_key=gnd.path_key(member->'destination'->>'relative_path') AND o.state IN ('pending','published'))
 AND NOT EXISTS(SELECT 1 FROM gnd.path_lease l WHERE l.root_id=member->'destination'->>'root_id' AND l.path_key=gnd.path_key(member->'destination'->>'relative_path')),
 'shared_reference_conflict','Destination occupied or leased'); paths:=array_append(paths,normalized);
 INSERT INTO gnd.occurrence(id,revision_id,member_key,root_id,relative_path,path_key,state,candidate_id)
 VALUES(gen_random_uuid(),revision,rm.member_key,member->'destination'->>'root_id',member->'destination'->>'relative_path',gnd.path_key(member->'destination'->>'relative_path'),'pending',proposed);
 END LOOP;
 RETURN jsonb_build_object('candidate_id',proposed,'item_id',itemid,'revision_id',revision,'purpose','occurrence','manifest_sha256',digest,'state','sealed');
END $$;

CREATE OR REPLACE FUNCTION gnd.occurrence_publish(req jsonb) RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
#variable_conflict use_variable
DECLARE batch gnd.candidate; it gnd.item; receipt gnd.file_receipt; member jsonb; source_row gnd.occurrence; rid uuid:=(req->'input'->>'receipt_id')::uuid; BEGIN
 SELECT * INTO batch FROM gnd.candidate WHERE id=(req->'input'->>'candidate_id')::uuid;
 PERFORM gnd.expect(req,batch.id); PERFORM gnd.expect(req,batch.item_id);
 SELECT * INTO it FROM gnd.item WHERE entity_id=batch.item_id;
 PERFORM gnd.need(batch.purpose='occurrence' AND batch.state='placed' AND batch.flow_id=(req->>'flow_id')::uuid
 AND it.state='admitted' AND it.current_revision_id=batch.revision_id AND it.admission_profile_set_id=(batch.manifest->>'profile_set_id')::uuid,
 'transition_not_allowed','Only a placed extra batch on the current admitted revision may publish');
 SELECT * INTO receipt FROM gnd.file_receipt WHERE id=rid;
 PERFORM gnd.need(receipt.candidate_id=batch.id AND receipt.flow_id=batch.flow_id AND receipt.manifest_digest=batch.manifest_digest
 AND receipt.receipt->>'state'='placed' AND receipt.authorization_binding->>'state'='held'
 AND length(receipt.authorization_binding->>'token')>0 AND receipt.authorization_binding->>'reservation_id'=receipt.receipt->>'reservation_id'
 AND receipt.authorization_binding->>'reservation_generation'=receipt.receipt->>'reservation_generation','placement_unverified','Exact trusted placement receipt and reservation required');
 FOR member IN SELECT value FROM jsonb_array_elements(batch.manifest->'members') LOOP
 PERFORM gnd.expect(req,(member->>'source_occurrence_id')::uuid);
 SELECT * INTO source_row FROM gnd.occurrence WHERE id=(member->>'source_occurrence_id')::uuid;
 PERFORM gnd.need(source_row.revision_id=batch.revision_id AND source_row.member_key=member->>'key' AND source_row.state='published'
 AND source_row.row_version=(member->>'source_occurrence_version')::bigint AND NOT EXISTS(SELECT 1 FROM gnd.path_lease l WHERE l.occurrence_id=source_row.id),
 'revision_conflict','Published source occurrence changed after seal'); END LOOP;
 PERFORM gnd.need((SELECT count(*) FROM gnd.occurrence o WHERE o.candidate_id=batch.id AND o.state='pending')=jsonb_array_length(batch.manifest->'members')
 AND NOT EXISTS(SELECT 1 FROM gnd.occurrence o JOIN gnd.path_lease l ON l.root_id=o.root_id AND l.path_key=o.path_key WHERE o.candidate_id=batch.id),
 'shared_reference_conflict','Extra batch pending membership or destination lease changed');
 UPDATE gnd.occurrence SET state='published',verified_receipt_id=rid,row_version=row_version+1 WHERE candidate_id=batch.id AND state='pending';
 UPDATE gnd.candidate SET state='published',row_version=row_version+1 WHERE id=batch.id;
 UPDATE gnd.item SET row_version=row_version+1 WHERE entity_id=batch.item_id;
 UPDATE gnd.entity SET row_version=row_version+1 WHERE id=batch.item_id;
 RETURN jsonb_build_object('candidate_id',batch.id,'item_id',batch.item_id,'revision_id',batch.revision_id,'purpose','occurrence','state','published','reservation_disposition','ownership_finalization_pending');
END $$;

CREATE OR REPLACE FUNCTION gnd.withdraw_batch_receipt(req jsonb) RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog AS $$
#variable_conflict use_variable
DECLARE receipt jsonb:=req->'input'->'receipt'; provenance jsonb:=req->'input'->'provenance'; batch gnd.candidate; wc gnd.withdrawal_case;
 member jsonb; observed jsonb; source_row jsonb; copy_member jsonb; lease gnd.path_lease; exact_binding boolean; BEGIN
 SELECT * INTO batch FROM gnd.candidate WHERE id=(receipt->>'candidate_id')::uuid;
 SELECT * INTO wc FROM gnd.withdrawal_case WHERE id=(provenance->>'case_id')::uuid;
 PERFORM gnd.need(wc.state='pending' AND wc.flow_id=(req->>'flow_id')::uuid
 AND EXISTS(SELECT 1 FROM jsonb_array_elements(wc.context->'batches') b WHERE b->>'candidate_id'=batch.id::text AND b->>'manifest_sha256'=batch.manifest_digest),
 'placement_unverified','Receipt batch was not captured by this pending withdrawal case');
 exact_binding:=jsonb_array_length(wc.context->'batches')>cardinality(wc.item_ids) OR batch.purpose='occurrence';
 FOR member IN SELECT value FROM jsonb_array_elements(batch.manifest->'members') LOOP
 SELECT o INTO source_row FROM jsonb_array_elements(wc.context->'occurrences') o WHERE o->>'candidate_id'=batch.id::text AND o->>'member_key'=member->>'key';
 SELECT v INTO observed FROM jsonb_array_elements(receipt->'members') v WHERE v->>'key'=member->>'key';
 SELECT v INTO copy_member FROM jsonb_array_elements(provenance->'withdrawal_manifest'->'members') v WHERE v->>'key'=member->>'key';
 PERFORM gnd.need((copy_member-ARRAY['source','destination','source_occurrence_id','source_occurrence_version'])=
 (member-ARRAY['source','destination','source_occurrence_id','source_occurrence_version']),
 'manifest_mismatch','Withdrawal copy must preserve exact member, bytes, child and shortcut identity');
 SELECT * INTO lease FROM gnd.path_lease WHERE occurrence_id=(source_row->>'id')::uuid AND case_id=wc.id;
 PERFORM gnd.need(source_row IS NOT NULL AND lease.occurrence_id IS NOT NULL AND lease.occurrence_version=(source_row->>'row_version')::bigint+1,
 'revision_conflict','Exact captured member occurrence lease required');
 PERFORM gnd.need((NOT exact_binding AND NOT(observed ? 'occurrence_id') AND NOT(observed ? 'occurrence_version'))
 OR (observed->>'occurrence_id'=source_row->>'id' AND (observed->>'occurrence_version')::bigint=lease.occurrence_version),
 'placement_unverified','Withdrawal disposition must identify the exact captured occurrence/version');
 END LOOP;
END $$;

CREATE OR REPLACE FUNCTION gnd.withdraw_batches_complete(req jsonb) RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
#variable_conflict use_variable
DECLARE wc gnd.withdrawal_case; receiptid uuid; fr gnd.file_receipt; batch jsonb; seen uuid[]:=ARRAY[]::uuid[]; itemid uuid; BEGIN
 SELECT * INTO wc FROM gnd.withdrawal_case WHERE id=(req->'input'->>'case_id')::uuid; PERFORM gnd.expect(req,wc.id);
 PERFORM gnd.need(wc.state='pending' AND wc.flow_id=(req->>'flow_id')::uuid AND jsonb_typeof(req->'input'->'receipt_ids')='array'
 AND jsonb_array_length(req->'input'->'receipt_ids')=jsonb_array_length(wc.context->'batches'),
 'transition_not_allowed','Pending case requires exactly one disposition receipt per captured placement batch');
 FOREACH itemid IN ARRAY wc.item_ids LOOP PERFORM gnd.expect(req,itemid); END LOOP;
 FOR receiptid IN SELECT value::uuid FROM jsonb_array_elements_text(req->'input'->'receipt_ids') LOOP
 SELECT * INTO fr FROM gnd.file_receipt WHERE id=receiptid;
 PERFORM gnd.need(fr.id IS NOT NULL AND fr.receipt->>'state'='withdrawn' AND fr.flow_id=wc.flow_id AND fr.provenance->>'case_id'=wc.id::text
 AND NOT(fr.candidate_id=ANY(seen)) AND EXISTS(SELECT 1 FROM jsonb_array_elements(wc.context->'batches') b WHERE b->>'candidate_id'=fr.candidate_id::text),
 'placement_unverified','Duplicate, extra, stale or wrong-case disposition receipt');
 PERFORM gnd.withdraw_batch_receipt(jsonb_build_object('flow_id',wc.flow_id,'input',jsonb_build_object('receipt',fr.receipt,'provenance',fr.provenance)));
 seen:=array_append(seen,fr.candidate_id); END LOOP;
 PERFORM gnd.need(NOT EXISTS(SELECT 1 FROM gnd.path_lease l JOIN gnd.occurrence o ON o.id=l.occurrence_id WHERE l.case_id=wc.id AND (o.row_version<>l.occurrence_version OR o.state<>'withdrawn'))
 AND (SELECT count(*) FROM gnd.path_lease l WHERE l.case_id=wc.id)=jsonb_array_length(wc.context->'occurrences'),
 'revision_conflict','Withdrawal source occurrence/lease coverage changed');
 UPDATE gnd.withdrawal_case SET state='complete',file_receipts=req->'input'->'receipt_ids',row_version=row_version+1 WHERE id=wc.id;
 DELETE FROM gnd.path_lease WHERE case_id=wc.id;
 RETURN jsonb_build_object('case_id',wc.id,'state','complete');
END $$;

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
 INSERT INTO gnd.occurrence(id,revision_id,member_key,root_id,relative_path,path_key,state,candidate_id) VALUES(gen_random_uuid(),revid,p->>'key',p->'destination'->>'root_id',p->'destination'->>'relative_path',gnd.path_key(p->'destination'->>'relative_path'),'pending',cid);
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

CREATE OR REPLACE FUNCTION gnd.publish_one(req jsonb,cid uuid,rid uuid,readmission boolean DEFAULT false) RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
#variable_conflict use_variable
DECLARE c gnd.candidate; it gnd.item; e gnd.environment; r gnd.file_receipt; m gnd.revision_member; BEGIN
 PERFORM gnd.expect(req,cid); SELECT * INTO c FROM gnd.candidate WHERE id=cid;
 PERFORM gnd.need(c.purpose='admission' AND c.state='placed' AND c.flow_id=(req->>'flow_id')::uuid,'transition_not_allowed','Candidate must be placed under this flow');
 SELECT * INTO it FROM gnd.item WHERE entity_id=c.item_id; SELECT * INTO e FROM gnd.environment WHERE entity_id=it.environment_id;
 PERFORM gnd.expect(req,c.item_id); PERFORM gnd.expect(req,e.entity_id);
 PERFORM gnd.need((NOT readmission AND it.state='preparing') OR (readmission AND it.state='withdrawn'),'transition_not_allowed','Wrong item lifecycle for publication');
 PERFORM gnd.need(e.profile_set_id=(c.manifest->>'profile_set_id')::uuid,'profile_conflict','Environment profile changed after seal');
 PERFORM gnd.need(gnd.requirements_ok(c.item_id,c.revision_id,e.profile_set_id),'mandatory_requirement_unsatisfied','Current acceptable mandatory assessments required');
 SELECT * INTO r FROM gnd.file_receipt WHERE id=rid;
 PERFORM gnd.need(r.candidate_id=cid AND r.flow_id=c.flow_id AND r.manifest_digest=c.manifest_digest AND r.receipt->>'state'='placed' AND r.authorization_binding->>'state'='held' AND length(r.authorization_binding->>'token')>0 AND r.authorization_binding->>'reservation_id'=r.receipt->>'reservation_id' AND r.authorization_binding->>'reservation_generation'=r.receipt->>'reservation_generation','placement_unverified','Trusted receipt/reservation binding absent');
 PERFORM gnd.need(NOT EXISTS(SELECT 1 FROM gnd.occurrence o JOIN gnd.path_lease l ON l.root_id=o.root_id AND l.path_key=o.path_key WHERE o.revision_id=c.revision_id),'shared_reference_conflict','Destination is leased for withdrawal');
 FOR m IN SELECT * FROM gnd.revision_member WHERE revision_id=c.revision_id AND child_item_id IS NOT NULL LOOP
 PERFORM gnd.expect(req,m.child_item_id);
 PERFORM gnd.need(EXISTS(SELECT 1 FROM gnd.item WHERE entity_id=m.child_item_id AND current_revision_id=m.child_revision_id AND state='admitted') AND NOT EXISTS(SELECT 1 FROM gnd.occurrence o JOIN gnd.path_lease l ON l.occurrence_id=o.id WHERE o.revision_id=m.child_revision_id),'invalid_endpoint','Child revision no longer current or is leased'); END LOOP;
 UPDATE gnd.item SET state='admitted',current_revision_id=c.revision_id,admission_profile_set_id=e.profile_set_id,row_version=row_version+1 WHERE entity_id=c.item_id;
 UPDATE gnd.entity SET row_version=row_version+1 WHERE id=c.item_id;
 UPDATE gnd.occurrence SET state='published',verified_receipt_id=rid,row_version=row_version+1 WHERE candidate_id=c.id;
 UPDATE gnd.candidate SET state='published',row_version=row_version+1 WHERE id=cid;
 RETURN jsonb_build_object('candidate_id',cid,'item_id',c.item_id,'revision_id',c.revision_id,'state','admitted','reservation_disposition','ownership_finalization_pending'); END $$;

CREATE OR REPLACE FUNCTION gnd.lifecycle_apply(action text,req jsonb) RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
#variable_conflict use_variable
DECLARE i jsonb:=req->'input'; c gnd.candidate; receipt jsonb; prov jsonb; auth jsonb; rid uuid; cid uuid; w gnd.withdrawal_case; id uuid; it gnd.item; x jsonb; a jsonb; ids uuid[]; outside uuid[]; dependencies jsonb; context jsonb; result jsonb; outputs jsonb:='[]'; source jsonb; eventid uuid; start_n numeric; end_n numeric; adapter text; valueset jsonb; field text; publish_list jsonb; working_req jsonb; proposed_ids uuid[]; copy_manifest jsonb; copy_member jsonb;
BEGIN
 CASE action
 WHEN 'occurrence.prepare' THEN RETURN gnd.occurrence_prepare(req);
 WHEN 'occurrence.publish' THEN RETURN gnd.occurrence_publish(req);
 WHEN 'receipt.import' THEN
 receipt:=i->'receipt'; prov:=i->'provenance'; auth:=i->'authorization'; rid:=(receipt->>'receipt_id')::uuid; cid:=(receipt->>'candidate_id')::uuid;
 SELECT * INTO c FROM gnd.candidate WHERE gnd.candidate.id=cid;
 PERFORM gnd.expect(req,cid);
 PERFORM gnd.need(c.id IS NOT NULL AND (receipt->>'flow_id')::uuid=(req->>'flow_id')::uuid AND receipt->>'format'='gnd.file-receipt.v1' AND receipt->>'state' IN ('placed','withdrawn') AND receipt->>'evidence_sha256'=gnd.digest_json(receipt-'evidence_sha256'),'manifest_mismatch','Receipt flow/manifest/digest mismatch');
 PERFORM gnd.need(jsonb_typeof(prov)='object' AND length(prov->>'evidence_ref')>0 AND length(prov->>'authorization_token')>0 AND prov->>'verified_at' IS NOT NULL AND auth->>'token'=prov->>'authorization_token' AND auth->>'reservation_id'=receipt->>'reservation_id' AND auth->>'reservation_generation'=receipt->>'reservation_generation' AND (receipt->>'reservation_generation')::bigint>0,'placement_unverified','Verified importer provenance and pinned authorization required');
 IF receipt->>'state'='placed' THEN
 PERFORM gnd.need(c.state='sealed' AND c.flow_id=(req->>'flow_id')::uuid AND auth->>'state'='held','transition_not_allowed','Placement requires sealed candidate and held reservation');
 PERFORM gnd.need(c.manifest_digest=receipt->>'manifest_sha256','manifest_mismatch','Placement receipt digest differs from sealed manifest');
 ELSE
 PERFORM gnd.withdraw_batch_receipt(req);
 PERFORM gnd.need(c.state='published' AND auth->>'state'='withdrawal_leased' AND (prov->>'case_id')::uuid IS NOT NULL AND EXISTS(SELECT 1 FROM gnd.withdrawal_case wc WHERE wc.id=(prov->>'case_id')::uuid AND wc.state='pending' AND wc.flow_id=(req->>'flow_id')::uuid AND c.item_id=ANY(wc.item_ids)),'transition_not_allowed','Withdrawal receipt requires live matching case and lease');
 copy_manifest:=prov->'withdrawal_manifest';
 PERFORM gnd.need(prov->>'original_manifest_sha256'=c.manifest_digest AND gnd.digest_json(copy_manifest)=receipt->>'manifest_sha256' AND copy_manifest->>'format'='gnd.manifest.v1' AND copy_manifest->>'candidate_id'=c.id::text AND copy_manifest->>'flow_id'=req->>'flow_id' AND copy_manifest->>'item_id'=c.item_id::text AND copy_manifest->>'revision_id'=c.revision_id::text AND copy_manifest->>'environment_id'=c.manifest->>'environment_id' AND copy_manifest->>'profile_set_id'=c.manifest->>'profile_set_id' AND jsonb_array_length(copy_manifest->'members')=jsonb_array_length(c.manifest->'members'),'manifest_mismatch','Withdrawal copy manifest must bind original candidate and case flow');
 END IF;
 PERFORM gnd.need(jsonb_typeof(receipt->'members')='array' AND jsonb_array_length(receipt->'members')=jsonb_array_length(c.manifest->'members'),'placement_unverified','Receipt must enumerate every member once');
 PERFORM gnd.need(NOT EXISTS(SELECT 1 FROM jsonb_array_elements(receipt->'members') z GROUP BY z->>'key' HAVING count(*)>1),'placement_unverified','Duplicate receipt members');
 FOR x IN SELECT * FROM jsonb_array_elements(c.manifest->'members') LOOP
 SELECT z INTO a FROM jsonb_array_elements(receipt->'members') z WHERE z->>'key'=x->>'key';
 PERFORM gnd.need(a->>'outcome'='complete' AND (x->>'kind'<>'file' OR (a->>'sha256'=x->>'sha256' AND a->>'byte_length'=x->>'byte_length')),'placement_unverified','Incomplete or mismatched member observation',jsonb_build_object('key',x->>'key'));
 IF receipt->>'state'='withdrawn' THEN
 SELECT z INTO copy_member FROM jsonb_array_elements(copy_manifest->'members') z WHERE z->>'key'=x->>'key';
 PERFORM gnd.need(copy_member->'source'=x->'destination' AND copy_member->>'kind'=x->>'kind' AND copy_member->'required'=x->'required' AND copy_member->'destination'<>copy_member->'source' AND (x->>'kind'<>'file' OR (copy_member->>'sha256'=x->>'sha256' AND copy_member->>'byte_length'=x->>'byte_length')),'manifest_mismatch','Withdrawal copy source/bytes differ from original published destination');
 PERFORM gnd.path_key(copy_member->'destination'->>'relative_path');
 PERFORM gnd.need(a->>'disposition' IN ('removed','retained_shared') AND a->>'copy_verified'='true','placement_unverified','Withdrawal requires verified copy and exact disposition');
 END IF;
 END LOOP;
 PERFORM gnd.need(NOT EXISTS(SELECT 1 FROM gnd.file_receipt WHERE gnd.file_receipt.id=rid),'revision_conflict','Receipt identity already imported');
 INSERT INTO gnd.file_receipt VALUES(rid,(receipt->>'flow_id')::uuid,cid,receipt->>'manifest_sha256',receipt,receipt->>'evidence_sha256',prov,auth,session_user,clock_timestamp());
 IF receipt->>'state'='placed' THEN UPDATE gnd.candidate SET state='placed',row_version=row_version+1 WHERE gnd.candidate.id=cid; END IF;
 RETURN jsonb_build_object('receipt_id',rid,'candidate_id',cid,'state',CASE WHEN receipt->>'state'='placed' THEN 'placed' ELSE 'withdrawal_verified' END);
 WHEN 'admit.publish' THEN RETURN gnd.publish_one(req,(i->>'candidate_id')::uuid,(i->>'receipt_id')::uuid,false);
 WHEN 'metadata.amend' THEN
 id:=(i->>'item_id')::uuid; PERFORM gnd.expect(req,id); SELECT * INTO it FROM gnd.item WHERE entity_id=id;
 PERFORM gnd.need(it.state='admitted' AND length(i->>'reason')>0 AND jsonb_typeof(i->'evidence') IN ('object','array'),'transition_not_allowed','Amendment needs admitted item and provenance');
 PERFORM gnd.need(NOT EXISTS(SELECT 1 FROM jsonb_object_keys(i) k WHERE k NOT IN ('item_id','name','typed_values','assessments','content_times','reason','evidence')),'transition_not_allowed','Metadata amendment cannot change content or paths');
 IF i ? 'name' THEN
 PERFORM gnd.need(length(i->>'name')>0 AND EXISTS(SELECT 1 FROM gnd.profile_set_member pm JOIN gnd.profile_version p ON p.profile_id=pm.profile_id AND p.version=pm.version WHERE pm.set_id=it.admission_profile_set_id AND p.definition->'metadata_amend_fields' ? 'entity.name'),'profile_conflict','Name amendment not profile-authorized');
 UPDATE gnd.entity SET name=i->>'name' WHERE gnd.entity.id=id; END IF;
 FOR adapter,valueset IN SELECT * FROM jsonb_each(coalesce(i->'typed_values','{}')) LOOP FOR field IN SELECT * FROM jsonb_object_keys(valueset) LOOP
 PERFORM gnd.need(EXISTS(SELECT 1 FROM gnd.profile_set_member pm JOIN gnd.profile_version p ON p.profile_id=pm.profile_id AND p.version=pm.version WHERE pm.set_id=it.admission_profile_set_id AND p.definition->'metadata_amend_fields' ? (adapter||'.'||field)),'profile_conflict','Typed field amendment not profile-authorized'); END LOOP; END LOOP;
 PERFORM gnd.set_typed(id,it.current_revision_id,coalesce(i->'typed_values','{}'),true);
 IF i ? 'content_times' THEN PERFORM gnd.need(EXISTS(SELECT 1 FROM gnd.profile_set_member pm JOIN gnd.profile_version p ON p.profile_id=pm.profile_id AND p.version=pm.version WHERE pm.set_id=it.admission_profile_set_id AND p.definition->'metadata_amend_fields' ? 'content_time'),'profile_conflict','Time correction not profile-authorized'); PERFORM gnd.record_times(req,id,it.current_revision_id,i->'content_times'); END IF;
 FOR a IN SELECT * FROM jsonb_array_elements(coalesce(i->'assessments','[]')) LOOP PERFORM gnd.record_assessment(req,a,id,it.current_revision_id,it.admission_profile_set_id); END LOOP;
 PERFORM gnd.need(gnd.requirements_ok(id,it.current_revision_id,it.admission_profile_set_id),'mandatory_requirement_unsatisfied','Amendment would invalidate mandatory assessment; withdraw first');
 UPDATE gnd.item SET row_version=row_version+1 WHERE entity_id=id; UPDATE gnd.entity SET row_version=row_version+1 WHERE gnd.entity.id=id;
 RETURN jsonb_build_object('item_id',id,'revision_id',it.current_revision_id,'bytes_changed',false);
 WHEN 'withdraw.begin' THEN
 id:=(i->>'case_id')::uuid; PERFORM gnd.expect(req,id);
 PERFORM gnd.need(NOT EXISTS(SELECT 1 FROM gnd.withdrawal_case WHERE gnd.withdrawal_case.id=id) AND jsonb_typeof(i->'item_ids')='array' AND jsonb_array_length(i->'item_ids')>0 AND length(i->>'reason')>0,'transition_not_allowed','New case and explicit nonempty item set required');
 SELECT array_agg(value::uuid ORDER BY value) INTO ids FROM jsonb_array_elements_text(i->'item_ids');
 PERFORM gnd.need(cardinality(ids)=(SELECT count(DISTINCT withdrawal_item.item_id) FROM unnest(ids) AS withdrawal_item(item_id)),'transition_not_allowed','Duplicate withdrawal item');
 FOREACH cid IN ARRAY ids LOOP PERFORM gnd.expect(req,cid); PERFORM gnd.need(EXISTS(SELECT 1 FROM gnd.item WHERE entity_id=cid AND state='admitted'),'transition_not_allowed','Withdrawal requires admitted items'); END LOOP;
 PERFORM gnd.need(NOT EXISTS(SELECT 1 FROM gnd.candidate cc JOIN gnd.item current_item ON current_item.entity_id=cc.item_id AND current_item.current_revision_id=cc.revision_id WHERE cc.item_id=ANY(ids) AND cc.purpose='occurrence' AND cc.state IN ('sealed','placed')),'transition_not_allowed','Unfinished extra placement batch blocks withdrawal');
 PERFORM gnd.need(NOT EXISTS(SELECT 1 FROM gnd.candidate cc JOIN gnd.item current_item ON current_item.entity_id=cc.item_id AND current_item.current_revision_id=cc.revision_id
 WHERE cc.item_id=ANY(ids) AND cc.state='published' AND EXISTS(SELECT 1 FROM gnd.occurrence oo WHERE oo.candidate_id=cc.id AND oo.state='published')
 AND (SELECT count(*) FROM gnd.occurrence oo WHERE oo.candidate_id=cc.id AND oo.state='published')<>jsonb_array_length(cc.manifest->'members')),
 'placement_unverified','Partially unavailable placement batch requires explicit reconciliation before withdrawal');
 FOREACH cid IN ARRAY ids LOOP PERFORM gnd.occurrence_capacity(req,cid); END LOOP;
 -- Recursive reverse dependency closure: every admitted required holder must be explicit.
 WITH RECURSIVE holders AS(SELECT unnest(ids) item_id UNION SELECT cr.item_id FROM holders h JOIN gnd.revision_member rm ON rm.child_item_id=h.item_id AND rm.required JOIN gnd.content_revision cr ON cr.id=rm.revision_id JOIN gnd.item it2 ON it2.entity_id=cr.item_id AND it2.current_revision_id=cr.id AND it2.state='admitted') SELECT array_agg(item_id ORDER BY item_id) FILTER(WHERE NOT(item_id=ANY(ids))) INTO outside FROM holders;
 PERFORM gnd.need(outside IS NULL,'shared_reference_conflict','Required admitted holders outside withdrawal set',jsonb_build_object('outside_holder_ids',outside));
 SELECT coalesce(jsonb_agg(jsonb_build_object('holder_id',cr.item_id,'child_item_id',rm.child_item_id,'child_revision_id',rm.child_revision_id,'required',rm.required) ORDER BY cr.item_id,rm.child_item_id),'[]') INTO dependencies FROM gnd.revision_member rm JOIN gnd.content_revision cr ON cr.id=rm.revision_id JOIN gnd.item its ON its.entity_id=cr.item_id AND its.current_revision_id=cr.id WHERE cr.item_id=ANY(ids) AND rm.child_item_id IS NOT NULL;
 PERFORM gnd.need(coalesce(i->'dependencies','[]')=dependencies,'revision_conflict','Caller dependency enumeration differs from database',jsonb_build_object('dependencies',dependencies));
 SELECT jsonb_build_object('items',(SELECT jsonb_agg(to_jsonb(z) ORDER BY z.entity_id) FROM gnd.item z WHERE z.entity_id=ANY(ids)),
 'entities',(SELECT jsonb_agg(to_jsonb(z) ORDER BY z.id) FROM gnd.entity z WHERE z.id=ANY(ids)),
 'members',(SELECT coalesce(jsonb_agg(to_jsonb(rm)),'[]') FROM gnd.revision_member rm JOIN gnd.item z ON z.current_revision_id=rm.revision_id WHERE z.entity_id=ANY(ids)),
 'batches',gnd.published_batches(ids),
 'occurrences',(SELECT coalesce(jsonb_agg(to_jsonb(o) ORDER BY o.id),'[]') FROM gnd.occurrence o JOIN gnd.item z ON z.current_revision_id=o.revision_id WHERE z.entity_id=ANY(ids) AND o.state='published'),
 'assessments',(SELECT coalesce(jsonb_agg(to_jsonb(z)),'[]') FROM gnd.assessment z WHERE z.item_id=ANY(ids)),
 'relations',(SELECT coalesce(jsonb_agg(to_jsonb(z)),'[]') FROM gnd.relation z WHERE z.source_id=ANY(ids) OR z.target_id=ANY(ids)),
 'content_times',(SELECT coalesce(jsonb_agg(to_jsonb(z)),'[]') FROM gnd.content_time_assertion z WHERE z.item_id=ANY(ids)),
 'profiles',(SELECT coalesce(jsonb_agg(to_jsonb(z)),'[]') FROM gnd.profile_set z WHERE z.id IN(SELECT admission_profile_set_id FROM gnd.item WHERE entity_id=ANY(ids)))) INTO context;
 INSERT INTO gnd.withdrawal_case VALUES(id,(req->>'flow_id')::uuid,ids,context,dependencies,'pending','[]',1);
 INSERT INTO gnd.path_lease SELECT o.id,id,o.root_id,o.path_key,o.row_version+1 FROM gnd.occurrence o JOIN gnd.item it2 ON it2.current_revision_id=o.revision_id WHERE it2.entity_id=ANY(ids) AND o.state='published';
 UPDATE gnd.occurrence SET state='withdrawn',row_version=row_version+1 WHERE state='published' AND revision_id IN(SELECT current_revision_id FROM gnd.item WHERE entity_id=ANY(ids));
 UPDATE gnd.item SET state='withdrawn',row_version=row_version+1 WHERE entity_id=ANY(ids); UPDATE gnd.entity SET row_version=row_version+1 WHERE gnd.entity.id=ANY(ids);
 RETURN jsonb_build_object('format','gnd.withdrawal-context.v1','case_id',id,'flow_id',req->>'flow_id','item_ids',ids,'generation',(SELECT generation+1 FROM gnd.catalog_state),'revisions',gnd.versions(req),'context',context,'shared_dependencies',dependencies,'state','pending');
 WHEN 'withdraw.complete' THEN RETURN gnd.withdraw_batches_complete(req);
 WHEN 'readmit.publish' THEN
 id:=(i->>'case_id')::uuid; PERFORM gnd.expect(req,id); SELECT * INTO w FROM gnd.withdrawal_case WHERE gnd.withdrawal_case.id=id;
 publish_list:=coalesce(i->'publications',jsonb_build_array(jsonb_build_object('candidate_id',i->>'candidate_id','receipt_id',i->>'receipt_id')));
 PERFORM gnd.need(w.state='complete' AND jsonb_typeof(publish_list)='array' AND jsonb_array_length(publish_list)=cardinality(w.item_ids),'transition_not_allowed','Complete case and exactly one new publication per affected item required');
 SELECT array_agg(cc.item_id ORDER BY cc.item_id) INTO proposed_ids FROM jsonb_array_elements(publish_list) z JOIN gnd.candidate cc ON cc.id=(z->>'candidate_id')::uuid;
 PERFORM gnd.need(proposed_ids=w.item_ids,'transition_not_allowed','Readmission publication set must exactly match case items');
 working_req:=req;
 FOR x IN SELECT * FROM jsonb_array_elements(publish_list) LOOP
 outputs:=outputs||jsonb_build_array(gnd.publish_one(working_req,(x->>'candidate_id')::uuid,(x->>'receipt_id')::uuid,true));
 working_req:=jsonb_set(working_req,'{expected_revisions}',gnd.versions(req));
 END LOOP;
 UPDATE gnd.withdrawal_case SET state='readmitted',row_version=row_version+1 WHERE gnd.withdrawal_case.id=id;
 RETURN jsonb_build_object('publications',outputs,'case_id',id,'shared_context_restored',false);
 WHEN 'retire' THEN
 id:=(i->>'item_id')::uuid; cid:=(i->>'case_id')::uuid; PERFORM gnd.expect(req,id); PERFORM gnd.expect(req,cid);
 SELECT * INTO w FROM gnd.withdrawal_case WHERE gnd.withdrawal_case.id=cid;
 PERFORM gnd.need(EXISTS(SELECT 1 FROM gnd.item WHERE entity_id=id AND state='withdrawn') AND w.state='complete' AND id=ANY(w.item_ids) AND length(i->>'reason')>0,'transition_not_allowed','Retirement requires completed withdrawal');
 UPDATE gnd.item SET state='retired',row_version=row_version+1 WHERE entity_id=id; UPDATE gnd.entity SET row_version=row_version+1 WHERE gnd.entity.id=id;
 IF NOT EXISTS(SELECT 1 FROM gnd.item WHERE entity_id=ANY(w.item_ids) AND state<>'retired') THEN UPDATE gnd.withdrawal_case SET state='retired',row_version=row_version+1 WHERE gnd.withdrawal_case.id=cid; END IF;
 RETURN jsonb_build_object('item_id',id,'state','retired');
 WHEN 'derive.publish' THEN
 PERFORM gnd.need(jsonb_typeof(i->'sources')='array' AND jsonb_array_length(i->'sources')>0 AND jsonb_typeof(i->'outputs')='array' AND jsonb_array_length(i->'outputs')>0 AND jsonb_typeof(i->'retire_source')='boolean','transition_not_allowed','Explicit sources/outputs/retire decision required');
 PERFORM gnd.need((SELECT count(*)=count(DISTINCT z->>'item_id') FROM jsonb_array_elements(i->'sources') z),'transition_not_allowed','Source identities must be unique');
 FOR source IN SELECT * FROM jsonb_array_elements(i->'sources') LOOP
 id:=(source->>'item_id')::uuid; PERFORM gnd.expect(req,id); SELECT * INTO it FROM gnd.item WHERE entity_id=id;
 PERFORM gnd.need(it.current_revision_id=(source->>'revision_id')::uuid AND it.state IN ('admitted','withdrawn'),'invalid_endpoint','Source revision must be current');
 IF (i->>'retire_source')::boolean THEN
 cid:=(source->>'case_id')::uuid; PERFORM gnd.expect(req,cid);
 PERFORM gnd.need(it.state='withdrawn' AND EXISTS(SELECT 1 FROM gnd.withdrawal_case WHERE gnd.withdrawal_case.id=cid AND state='complete' AND id=ANY(item_ids)),'transition_not_allowed','Retire-source requires completed source withdrawal'); END IF;
 IF source ? 'range' THEN PERFORM gnd.need(source->'range'->>'kind' IN ('seconds','pages','lines') AND source->'range'->>'start' ~ '^[0-9]+(\.[0-9]+)?$' AND source->'range'->>'end' ~ '^[0-9]+(\.[0-9]+)?$','transition_not_allowed','Unsupported source range'); PERFORM gnd.need((source->'range'->>'end')::numeric>=(source->'range'->>'start')::numeric,'transition_not_allowed','Reversed source range'); END IF;
 END LOOP;
 working_req:=req; FOR x IN SELECT * FROM jsonb_array_elements(i->'outputs') LOOP outputs:=outputs||jsonb_build_array(gnd.publish_one(working_req,(x->>'candidate_id')::uuid,(x->>'receipt_id')::uuid,false)); working_req:=jsonb_set(working_req,'{expected_revisions}',gnd.versions(req)); END LOOP;
 INSERT INTO gnd.lifecycle_event(operation_id,action,subjects,explanation) VALUES((req->>'operation_id')::uuid,'derive.publish',jsonb_build_object('sources',i->'sources','outputs',outputs,'actor',req->'actor','principal',session_user),'Explicit source-to-result derivation') RETURNING gnd.lifecycle_event.id INTO eventid;
 FOR source IN SELECT * FROM jsonb_array_elements(i->'sources') LOOP FOR x IN SELECT * FROM jsonb_array_elements(outputs) LOOP
 PERFORM gnd.need(source->>'item_id'<>x->>'item_id','invalid_endpoint','Derived output must have new identity');
 INSERT INTO gnd.derivation VALUES(eventid,(source->>'item_id')::uuid,(source->>'revision_id')::uuid,(x->>'item_id')::uuid,(x->>'revision_id')::uuid,source->'range'); END LOOP;
 IF (i->>'retire_source')::boolean THEN UPDATE gnd.item SET state='retired',row_version=row_version+1 WHERE entity_id=(source->>'item_id')::uuid; UPDATE gnd.entity SET row_version=row_version+1 WHERE gnd.entity.id=(source->>'item_id')::uuid; END IF; END LOOP;
 RETURN jsonb_build_object('outputs',outputs,'sources',i->'sources','retire_source',i->'retire_source');
 ELSE PERFORM gnd.refuse('transition_not_allowed','Unknown lifecycle action'); END CASE; END $$;

CREATE OR REPLACE FUNCTION gnd.read_rows(action text,f jsonb,bound integer) RETURNS TABLE(key1 text,key2 text,data jsonb) LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS $$
#variable_conflict use_variable
BEGIN CASE action
 WHEN 'inventory.search' THEN RETURN QUERY
 SELECT e.name_key COLLATE "C",e.id::text,jsonb_build_object('entity',to_jsonb(e),'item',to_jsonb(it),'occurrences',(SELECT coalesce(jsonb_agg(to_jsonb(o)||jsonb_build_object('last_verified_at',fr.imported_at)),'[]') FROM gnd.occurrence o LEFT JOIN gnd.file_receipt fr ON fr.id=o.verified_receipt_id WHERE o.revision_id=it.current_revision_id AND o.state='published'),'profile_reassessment_required',it.admission_profile_set_id<>env.profile_set_id)
 FROM gnd.entity e JOIN gnd.item it ON it.entity_id=e.id AND it.state='admitted' JOIN gnd.environment env ON env.entity_id=it.environment_id
 WHERE (NOT(f ? 'environment_id') OR it.environment_id=(f->>'environment_id')::uuid) AND (NOT(f ? 'kind') OR it.kind=f->>'kind') AND (NOT(f ? 'name_prefix') OR left(e.name_key,length(f->>'name_prefix'))=lower(f->>'name_prefix'));
 WHEN 'item.context' THEN RETURN QUERY SELECT ''::text,''::text,gnd.context((f->>'item_id')::uuid,bound) WHERE gnd.context((f->>'item_id')::uuid,bound) IS NOT NULL;
 WHEN 'relation.neighbors' THEN RETURN QUERY
 SELECT r.id::text,''::text,to_jsonb(r) FROM gnd.relation r WHERE (r.source_id=(f->>'item_id')::uuid OR r.target_id=(f->>'item_id')::uuid) AND r.state='accepted' AND gnd.relation_applicable(r);
 WHEN 'assessment.queue' THEN RETURN QUERY
 SELECT e.name_key COLLATE "C",e.id::text||':'||ps.id::text||':'||(requirement->>'id'),jsonb_build_object('item_id',e.id,'name',e.name,'revision_id',it.current_revision_id,'profile_set_id',ps.id,'requirement',requirement,'assessment',to_jsonb(a),'coverage',CASE WHEN a.id IS NULL THEN 'unassessed' WHEN a.value_version<>gnd.value_version(it.entity_id,it.current_revision_id,requirement->>'adapter') THEN 'stale' WHEN a.result='checked_absent' THEN 'assessed_absence' WHEN a.result='not_applicable' THEN 'inapplicable' WHEN gnd.assessment_ok(a,requirement) THEN 'acceptable' ELSE 'unsatisfied' END,'profile_reassessment_required',ps.id<>it.admission_profile_set_id)
 FROM gnd.item it JOIN gnd.entity e ON e.id=it.entity_id JOIN gnd.environment env ON env.entity_id=it.environment_id JOIN gnd.profile_set ps ON ps.id=it.admission_profile_set_id OR ps.id=env.profile_set_id CROSS JOIN LATERAL jsonb_array_elements(ps.requirements) requirement
 LEFT JOIN gnd.assessment a ON a.item_id=it.entity_id AND a.revision_id=it.current_revision_id AND a.profile_set_id=ps.id AND a.requirement_id=requirement->>'id' AND a.is_current
 WHERE it.state='admitted' AND (NOT(f ? 'environment_id') OR it.environment_id=(f->>'environment_id')::uuid) AND (NOT(f ? 'mandatory_only') OR NOT(f->>'mandatory_only')::boolean OR (requirement->>'mandatory')::boolean) AND (a.id IS NULL OR NOT gnd.assessment_ok(a,requirement));
 WHEN 'candidate.inspect' THEN
 IF f ? 'case_id' THEN RETURN QUERY SELECT w.id::text,''::text,to_jsonb(w)||jsonb_build_object('leases',(SELECT coalesce(jsonb_agg(to_jsonb(l)),'[]') FROM gnd.path_lease l WHERE l.case_id=w.id)) FROM gnd.withdrawal_case w WHERE w.id=(f->>'case_id')::uuid;
 ELSE RETURN QUERY SELECT c.id::text,''::text,to_jsonb(c)||jsonb_build_object('occurrences',(SELECT coalesce(jsonb_agg(to_jsonb(o)),'[]') FROM gnd.occurrence o WHERE o.candidate_id=c.id),'receipts',(SELECT coalesce(jsonb_agg(to_jsonb(r)),'[]') FROM gnd.file_receipt r WHERE r.candidate_id=c.id)) FROM gnd.candidate c WHERE c.id=(f->>'candidate_id')::uuid; END IF;
 WHEN 'operation.inspect' THEN RETURN QUERY SELECT o.id::text,''::text,to_jsonb(o) FROM gnd.operation o WHERE o.id=(f->>'operation_id')::uuid;
 WHEN 'history.list' THEN RETURN QUERY
 SELECT to_char(ev.recorded_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),ev.id::text,to_jsonb(ev) FROM gnd.lifecycle_event ev
 WHERE NOT(f ? 'subject_id') OR jsonb_path_exists(ev.subjects,'$.** ? (@ == $subject)',jsonb_build_object('subject',f->>'subject_id'));
 WHEN 'review.list' THEN RETURN QUERY
 SELECT r.id::text,''::text,to_jsonb(r)||jsonb_build_object('coverage',CASE WHEN r.state='disputed' THEN 'disputed' WHEN NOT gnd.relation_applicable(r) THEN 'stale_or_excluded' ELSE r.state END) FROM gnd.relation r WHERE (r.state<>'accepted' OR NOT gnd.relation_applicable(r)) AND (NOT(f ? 'environment_id') OR r.responsible_environment_id=(f->>'environment_id')::uuid);
 ELSE PERFORM gnd.refuse('transition_not_allowed','Unknown read API'); END CASE; END $$;


DO $$ DECLARE entry text; BEGIN
 FOREACH entry IN ARRAY ARRAY['occurrence.prepare','occurrence.publish'] LOOP
 EXECUTE format('CREATE OR REPLACE FUNCTION gnd_api.%I(req jsonb) RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog SET timezone=''UTC'' AS %L',replace(entry,'.','_')||'_v1','SELECT gnd.apply('||quote_literal(entry)||',req)');
 END LOOP;
END $$;
-- New helpers remain private; existing function owners and grants are preserved.
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA gnd FROM PUBLIC,gnd_application,gnd_receipt_importer,gnd_inspector;
DO $$ DECLARE fn record; BEGIN
 FOR fn IN SELECT proc.oid::regprocedure signature FROM pg_proc proc JOIN pg_namespace ns ON ns.oid=proc.pronamespace WHERE ns.nspname IN ('gnd','gnd_api') LOOP
 EXECUTE format('ALTER FUNCTION %s OWNER TO gnd_owner',fn.signature); END LOOP;
END $$;
REVOKE ALL ON FUNCTION gnd_api.occurrence_prepare_v1(jsonb),gnd_api.occurrence_publish_v1(jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION gnd_api.occurrence_prepare_v1(jsonb),gnd_api.occurrence_publish_v1(jsonb) TO gnd_application;
INSERT INTO gnd.schema_migration VALUES(8,'gnd.occurrence-batches.contract.1',clock_timestamp());
COMMIT;

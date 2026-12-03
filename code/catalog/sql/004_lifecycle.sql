BEGIN;
CREATE OR REPLACE FUNCTION gnd.publish_one(req jsonb,cid uuid,rid uuid,readmission boolean DEFAULT false) RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
#variable_conflict use_variable
DECLARE c gnd.candidate; it gnd.item; e gnd.environment; r gnd.file_receipt; m gnd.revision_member; BEGIN
 PERFORM gnd.expect(req,cid); SELECT * INTO c FROM gnd.candidate WHERE id=cid;
 PERFORM gnd.need(c.state='placed' AND c.flow_id=(req->>'flow_id')::uuid,'transition_not_allowed','Candidate must be placed under this flow');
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
 UPDATE gnd.occurrence SET state='published',verified_receipt_id=rid,row_version=row_version+1 WHERE revision_id=c.revision_id;
 UPDATE gnd.candidate SET state='published',row_version=row_version+1 WHERE id=cid;
 RETURN jsonb_build_object('candidate_id',cid,'item_id',c.item_id,'revision_id',c.revision_id,'state','admitted','reservation_disposition','ownership_finalization_pending'); END $$;
CREATE OR REPLACE FUNCTION gnd.lifecycle_apply(action text,req jsonb) RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
#variable_conflict use_variable
DECLARE i jsonb:=req->'input'; c gnd.candidate; receipt jsonb; prov jsonb; auth jsonb; rid uuid; cid uuid; w gnd.withdrawal_case; id uuid; it gnd.item; x jsonb; a jsonb; ids uuid[]; outside uuid[]; dependencies jsonb; context jsonb; result jsonb; outputs jsonb:='[]'; source jsonb; eventid uuid; start_n numeric; end_n numeric; adapter text; valueset jsonb; field text; publish_list jsonb; working_req jsonb; proposed_ids uuid[]; copy_manifest jsonb; copy_member jsonb;
BEGIN
 CASE action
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
 -- Recursive reverse dependency closure: every admitted required holder must be explicit.
 WITH RECURSIVE holders AS(SELECT unnest(ids) item_id UNION SELECT cr.item_id FROM holders h JOIN gnd.revision_member rm ON rm.child_item_id=h.item_id AND rm.required JOIN gnd.content_revision cr ON cr.id=rm.revision_id JOIN gnd.item it2 ON it2.entity_id=cr.item_id AND it2.current_revision_id=cr.id AND it2.state='admitted') SELECT array_agg(item_id ORDER BY item_id) FILTER(WHERE NOT(item_id=ANY(ids))) INTO outside FROM holders;
 PERFORM gnd.need(outside IS NULL,'shared_reference_conflict','Required admitted holders outside withdrawal set',jsonb_build_object('outside_holder_ids',outside));
 SELECT coalesce(jsonb_agg(jsonb_build_object('holder_id',cr.item_id,'child_item_id',rm.child_item_id,'child_revision_id',rm.child_revision_id,'required',rm.required) ORDER BY cr.item_id,rm.child_item_id),'[]') INTO dependencies FROM gnd.revision_member rm JOIN gnd.content_revision cr ON cr.id=rm.revision_id JOIN gnd.item its ON its.entity_id=cr.item_id AND its.current_revision_id=cr.id WHERE cr.item_id=ANY(ids) AND rm.child_item_id IS NOT NULL;
 PERFORM gnd.need(coalesce(i->'dependencies','[]')=dependencies,'revision_conflict','Caller dependency enumeration differs from database',jsonb_build_object('dependencies',dependencies));
 SELECT jsonb_build_object('items',(SELECT jsonb_agg(to_jsonb(z) ORDER BY z.entity_id) FROM gnd.item z WHERE z.entity_id=ANY(ids)),
 'entities',(SELECT jsonb_agg(to_jsonb(z) ORDER BY z.id) FROM gnd.entity z WHERE z.id=ANY(ids)),
 'members',(SELECT coalesce(jsonb_agg(to_jsonb(rm)),'[]') FROM gnd.revision_member rm JOIN gnd.item z ON z.current_revision_id=rm.revision_id WHERE z.entity_id=ANY(ids)),
 'occurrences',(SELECT coalesce(jsonb_agg(to_jsonb(o)),'[]') FROM gnd.occurrence o JOIN gnd.item z ON z.current_revision_id=o.revision_id WHERE z.entity_id=ANY(ids)),
 'assessments',(SELECT coalesce(jsonb_agg(to_jsonb(z)),'[]') FROM gnd.assessment z WHERE z.item_id=ANY(ids)),
 'relations',(SELECT coalesce(jsonb_agg(to_jsonb(z)),'[]') FROM gnd.relation z WHERE z.source_id=ANY(ids) OR z.target_id=ANY(ids)),
 'content_times',(SELECT coalesce(jsonb_agg(to_jsonb(z)),'[]') FROM gnd.content_time_assertion z WHERE z.item_id=ANY(ids)),
 'profiles',(SELECT coalesce(jsonb_agg(to_jsonb(z)),'[]') FROM gnd.profile_set z WHERE z.id IN(SELECT admission_profile_set_id FROM gnd.item WHERE entity_id=ANY(ids)))) INTO context;
 INSERT INTO gnd.withdrawal_case VALUES(id,(req->>'flow_id')::uuid,ids,context,dependencies,'pending','[]',1);
 INSERT INTO gnd.path_lease SELECT o.id,id,o.root_id,o.path_key,o.row_version+1 FROM gnd.occurrence o JOIN gnd.item it2 ON it2.current_revision_id=o.revision_id WHERE it2.entity_id=ANY(ids) AND o.state='published';
 UPDATE gnd.occurrence SET state='withdrawn',row_version=row_version+1 WHERE revision_id IN(SELECT current_revision_id FROM gnd.item WHERE entity_id=ANY(ids));
 UPDATE gnd.item SET state='withdrawn',row_version=row_version+1 WHERE entity_id=ANY(ids); UPDATE gnd.entity SET row_version=row_version+1 WHERE gnd.entity.id=ANY(ids);
 RETURN jsonb_build_object('format','gnd.withdrawal-context.v1','case_id',id,'flow_id',req->>'flow_id','item_ids',ids,'generation',(SELECT generation+1 FROM gnd.catalog_state),'revisions',gnd.versions(req),'context',context,'shared_dependencies',dependencies,'state','pending');
 WHEN 'withdraw.complete' THEN
 id:=(i->>'case_id')::uuid; PERFORM gnd.expect(req,id); SELECT * INTO w FROM gnd.withdrawal_case WHERE gnd.withdrawal_case.id=id;
 PERFORM gnd.need(w.state='pending' AND w.flow_id=(req->>'flow_id')::uuid AND jsonb_typeof(i->'receipt_ids')='array' AND jsonb_array_length(i->'receipt_ids')=cardinality(w.item_ids),'transition_not_allowed','Pending case and verified receipt IDs required');
 FOREACH cid IN ARRAY w.item_ids LOOP
 PERFORM gnd.expect(req,cid);
 PERFORM gnd.need(EXISTS(SELECT 1 FROM gnd.file_receipt fr JOIN gnd.candidate cc ON cc.id=fr.candidate_id JOIN gnd.item ii ON ii.current_revision_id=cc.revision_id WHERE ii.entity_id=cid AND fr.id IN(SELECT value::uuid FROM jsonb_array_elements_text(i->'receipt_ids')) AND fr.provenance->>'case_id'=id::text AND fr.receipt->>'state'='withdrawn'),'placement_unverified','Every item requires imported withdrawal disposition'); END LOOP;
 PERFORM gnd.need(NOT EXISTS(SELECT 1 FROM gnd.path_lease l JOIN gnd.occurrence o ON o.id=l.occurrence_id WHERE l.case_id=id AND (o.row_version<>l.occurrence_version OR o.state<>'withdrawn')),'revision_conflict','Withdrawal source lease changed');
 UPDATE gnd.withdrawal_case SET state='complete',file_receipts=i->'receipt_ids',row_version=row_version+1 WHERE gnd.withdrawal_case.id=id;
 DELETE FROM gnd.path_lease WHERE case_id=id;
 RETURN jsonb_build_object('case_id',id,'state','complete');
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
INSERT INTO gnd.schema_migration VALUES(4,'gnd.candidate.contract.1',clock_timestamp()) ON CONFLICT DO NOTHING;
COMMIT;

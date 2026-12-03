BEGIN;
CREATE OR REPLACE FUNCTION gnd.relations_apply(action text,req jsonb) RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
#variable_conflict use_variable
DECLARE i jsonb:=req->'input'; id uuid; it gnd.item; r gnd.relation; t gnd.relation_type; d jsonb; src gnd.entity; dst gnd.entity; aid uuid; ps uuid; rev uuid; BEGIN
 CASE action
 WHEN 'assessment.record' THEN
 id:=(i->>'item_id')::uuid; rev:=(i->>'revision_id')::uuid; ps:=(i->>'profile_set_id')::uuid; PERFORM gnd.expect(req,id);
 SELECT * INTO it FROM gnd.item WHERE entity_id=id;
 PERFORM gnd.need(it.state IN ('preparing','admitted','withdrawn') AND EXISTS(SELECT 1 FROM gnd.content_revision WHERE item_id=id AND gnd.content_revision.id=rev) AND (it.admission_profile_set_id=ps OR EXISTS(SELECT 1 FROM gnd.candidate c WHERE c.item_id=id AND c.revision_id=rev AND c.manifest->>'profile_set_id'=ps::text) OR EXISTS(SELECT 1 FROM gnd.environment e WHERE e.entity_id=it.environment_id AND e.profile_set_id=ps)),'invalid_endpoint','Assessment binding is not current/pinned/reassessment scope');
 aid:=gnd.record_assessment(req,i->'assessment',id,rev,ps);
 UPDATE gnd.item SET row_version=row_version+1 WHERE entity_id=id; UPDATE gnd.entity SET row_version=row_version+1 WHERE gnd.entity.id=id;
 RETURN jsonb_build_object('assessment_id',aid,'item_id',id,'revision_id',rev);
 WHEN 'relation.record' THEN
 id:=(i->>'id')::uuid; PERFORM gnd.expect(req,id); PERFORM gnd.need(NOT EXISTS(SELECT 1 FROM gnd.relation WHERE gnd.relation.id=id),'revision_conflict','Relation ID exists');
 IF i ? 'type_definition' THEN
 d:=i->'type_definition';
 PERFORM gnd.need(jsonb_typeof(d->'source_kinds')='array' AND jsonb_typeof(d->'target_kinds')='array' AND d->>'revision_binding' IN ('none','both','item_endpoints') AND jsonb_typeof(d->'accepted_basis')='array' AND d->>'decision_rule'='authorized_principal' AND jsonb_typeof(d->'authorized_deciders')='array' AND jsonb_array_length(d->'authorized_deciders')>0,'invalid_endpoint','Unsupported relation type contract');
 PERFORM gnd.need(NOT EXISTS(SELECT 1 FROM gnd.relation_type rt WHERE rt.type_id=i->>'type_id' AND rt.version=(i->>'type_version')::integer AND (rt.definition<>d OR rt.owner_key<>i->>'type_owner_key')),'profile_conflict','Immutable relation type reused');
 INSERT INTO gnd.relation_type VALUES(i->>'type_id',(i->>'type_version')::integer,i->>'type_owner_key',d) ON CONFLICT DO NOTHING;
 END IF;
 SELECT * INTO t FROM gnd.relation_type WHERE type_id=i->>'type_id' AND version=(i->>'type_version')::integer;
 SELECT * INTO src FROM gnd.entity WHERE gnd.entity.id=(i->>'source_id')::uuid; SELECT * INTO dst FROM gnd.entity WHERE gnd.entity.id=(i->>'target_id')::uuid;
 PERFORM gnd.need(src.id IS NOT NULL AND dst.id IS NOT NULL AND t.type_id IS NOT NULL AND t.definition->'source_kinds' ? src.kind AND t.definition->'target_kinds' ? dst.kind AND t.definition->'accepted_basis' ? (i->>'basis') AND length(i->>'reason')>0 AND jsonb_typeof(i->'evidence') IN ('object','array'),'invalid_endpoint','Relation endpoint/type/basis/evidence invalid');
 PERFORM gnd.expect(req,src.id); PERFORM gnd.expect(req,dst.id); PERFORM gnd.expect(req,(i->>'responsible_environment_id')::uuid);
 PERFORM gnd.need(EXISTS(SELECT 1 FROM gnd.environment WHERE entity_id=(i->>'responsible_environment_id')::uuid),'invalid_endpoint','Responsible environment missing');
 PERFORM gnd.need((t.definition->>'revision_binding'<>'both' OR (src.kind='item' AND dst.kind='item' AND i->>'source_revision_id' IS NOT NULL AND i->>'target_revision_id' IS NOT NULL)) AND (t.definition->>'revision_binding'<>'item_endpoints' OR ((src.kind<>'item' OR i->>'source_revision_id' IS NOT NULL) AND (dst.kind<>'item' OR i->>'target_revision_id' IS NOT NULL))),'invalid_endpoint','Required revision binding missing');
 PERFORM gnd.need((i->>'source_revision_id' IS NULL OR EXISTS(SELECT 1 FROM gnd.content_revision WHERE item_id=src.id AND gnd.content_revision.id=(i->>'source_revision_id')::uuid)) AND (i->>'target_revision_id' IS NULL OR EXISTS(SELECT 1 FROM gnd.content_revision WHERE item_id=dst.id AND gnd.content_revision.id=(i->>'target_revision_id')::uuid)),'invalid_endpoint','Revision binding belongs to another item');
 INSERT INTO gnd.relation VALUES(id,t.type_id,t.version,src.id,dst.id,(i->>'source_revision_id')::uuid,(i->>'target_revision_id')::uuid,(i->>'responsible_environment_id')::uuid,i->>'basis',i->'evidence','proposed',req->'actor',i->>'reason',1);
 RETURN jsonb_build_object('relation_id',id,'state','proposed');
 WHEN 'relation.decide' THEN
 id:=(i->>'id')::uuid; PERFORM gnd.expect(req,id); SELECT * INTO r FROM gnd.relation WHERE gnd.relation.id=id;
 SELECT * INTO t FROM gnd.relation_type WHERE type_id=r.type_id AND version=r.type_version;
 PERFORM gnd.need(r.id IS NOT NULL AND i->>'state' IN ('accepted','disputed','rejected','superseded') AND r.state<>'superseded' AND length(i->>'reason')>0 AND t.definition->'authorized_deciders' ? session_user::text,'transition_not_allowed','Decision requires authenticated type authority and valid state');
 IF i->>'state'='accepted' THEN PERFORM gnd.need(gnd.relation_applicable(r),'invalid_endpoint','Cannot accept stale or excluded endpoint relation'); END IF;
 UPDATE gnd.relation SET state=i->>'state',reason=i->>'reason',actor=req->'actor'||jsonb_build_object('principal',session_user),row_version=row_version+1 WHERE gnd.relation.id=id;
 RETURN jsonb_build_object('relation_id',id,'state',i->>'state');
 ELSE PERFORM gnd.refuse('transition_not_allowed','Unknown relation/assessment action'); END CASE; END $$;
CREATE OR REPLACE FUNCTION gnd.apply(action text,req jsonb) RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
#variable_conflict use_variable
DECLARE op uuid; prior gnd.operation; semantic jsonb; data jsonb; result jsonb; detail text; k text; v jsonb; BEGIN
 PERFORM gnd.envelope(req,true); op:=(req->>'operation_id')::uuid;
 PERFORM pg_advisory_xact_lock(731194,1);
 semantic:=jsonb_build_object('action',action,'request',req);
 SELECT * INTO prior FROM gnd.operation WHERE id=op;
 IF prior.id IS NOT NULL THEN
 IF prior.semantic_input<>semantic THEN RETURN gnd.response(op,'rejected','{}',gnd.versions(req),jsonb_build_object('code','operation_identity_conflict','message','Logical operation ID reused with different normalized input','details',jsonb_build_object('original_action',prior.action))); END IF;
 RETURN prior.result||jsonb_build_object('status','replayed','original_status',prior.result->>'status','original_result',prior.result,'error',NULL);
 END IF;
 BEGIN
 FOR k,v IN SELECT * FROM jsonb_each(req->'expected_revisions') LOOP PERFORM gnd.expect(req,k::uuid); END LOOP;
 IF action IN ('profile.register','organization.record','environment.configure','reference.record','candidate.prepare','candidate.abandon') THEN data:=gnd.admin_apply(action,req);
 ELSIF action IN ('assessment.record','relation.record','relation.decide') THEN data:=gnd.relations_apply(action,req);
 ELSE data:=gnd.lifecycle_apply(action,req); END IF;
 UPDATE gnd.catalog_state SET generation=generation+1 WHERE singleton;
 INSERT INTO gnd.lifecycle_event(operation_id,action,subjects,explanation) VALUES(op,action,jsonb_build_object('input',req->'input','result',data,'actor',req->'actor','principal',session_user),coalesce(req->'input'->>'reason',action)) ON CONFLICT ON CONSTRAINT lifecycle_event_operation_id_action_key DO NOTHING;
 result:=gnd.response(op,'applied',data,gnd.versions(req));
 EXCEPTION WHEN SQLSTATE 'GN001' THEN
 GET STACKED DIAGNOSTICS detail=PG_EXCEPTION_DETAIL;
 result:=gnd.response(op,'rejected','{}',gnd.versions(req),detail::jsonb);
 WHEN invalid_text_representation OR numeric_value_out_of_range OR invalid_parameter_value OR datetime_field_overflow OR invalid_datetime_format THEN
 result:=gnd.response(op,'rejected','{}',gnd.versions(req),jsonb_build_object('code','transition_not_allowed','message','Malformed domain input','details',jsonb_build_object('sqlstate',SQLSTATE)));
 END;
 result:=gnd.public_json(result);
 INSERT INTO gnd.operation(id,flow_id,action,semantic_input,result) VALUES(op,(req->>'flow_id')::uuid,action,semantic,result);
 RETURN result; END $$;
-- Public entrypoints only. Internal dispatch/helpers receive no execution grants.
DO $$ DECLARE action text; name text; BEGIN FOREACH action IN ARRAY ARRAY['profile.register','organization.record','environment.configure','reference.record','candidate.prepare','candidate.abandon','assessment.record','relation.record','relation.decide','receipt.import','admit.publish','metadata.amend','withdraw.begin','withdraw.complete','readmit.publish','derive.publish','retire'] LOOP
 name:=replace(action,'.','_')||'_v1';
 EXECUTE format('CREATE OR REPLACE FUNCTION gnd_api.%I(req jsonb) RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog SET timezone=''UTC'' AS %L',name,'SELECT gnd.apply('||quote_literal(action)||',req)');
 END LOOP; END $$;
INSERT INTO gnd.schema_migration VALUES(5,'gnd.candidate.contract.1',clock_timestamp()) ON CONFLICT DO NOTHING;
COMMIT;

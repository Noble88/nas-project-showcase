-- Narrow read-only owner observations. No native, filesystem or quiescence claim.
BEGIN;
CREATE OR REPLACE FUNCTION gnd_api.owner_snapshot_v1(req jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
#variable_conflict use_variable
DECLARE i jsonb:=req->'input'; variant text:=i->>'variant'; cid uuid; caseid uuid;
 oid uuid; itemid uuid; revid uuid; occurrenceid uuid; c gnd.candidate; it gnd.item;
 w gnd.withdrawal_case; op gnd.operation; fr gnd.file_receipt; occ gnd.occurrence;
 member gnd.revision_member; rep gnd.representation; batch jsonb; result jsonb;
 publications jsonb; complete_applied boolean:=false; generation bigint; child jsonb; childrows jsonb:='[]';
BEGIN
 PERFORM gnd.envelope(req,false);
 PERFORM pg_advisory_xact_lock_shared(731194,1);
 SELECT s.generation INTO generation FROM gnd.catalog_state s WHERE s.singleton;
 PERFORM gnd.need(variant IN ('publication','withdrawal','member'),'transition_not_allowed','Unknown owner snapshot variant');
 IF variant='publication' THEN
  PERFORM gnd.need(NOT EXISTS(SELECT 1 FROM jsonb_object_keys(i) k WHERE k NOT IN ('variant','candidate_id','operation_id','receipt_id')) AND i->>'candidate_id' IS NOT NULL AND i->>'operation_id' IS NOT NULL,'transition_not_allowed','Exact publication selectors required');
  cid:=(i->>'candidate_id')::uuid; oid:=(i->>'operation_id')::uuid;
  SELECT x.* INTO c FROM gnd.candidate x WHERE x.id=cid;
  PERFORM gnd.need(c.id IS NOT NULL,'invalid_endpoint','Candidate unavailable');
  SELECT x.* INTO it FROM gnd.item x WHERE x.entity_id=c.item_id;
  SELECT x.* INTO op FROM gnd.operation x WHERE x.id=oid;
  IF i ? 'receipt_id' THEN
   SELECT x.* INTO fr FROM gnd.file_receipt x WHERE x.id=(i->>'receipt_id')::uuid AND x.candidate_id=cid;
   PERFORM gnd.need(fr.id IS NOT NULL,'placement_unverified','Candidate receipt unavailable');
  END IF;
  SELECT coalesce(jsonb_agg(jsonb_build_object('operation_id',p.id,'action',p.action) ORDER BY p.recorded_at,p.id),'[]') INTO publications
   FROM gnd.operation p WHERE p.result->>'status'='applied'
    AND p.action IN ('admit.publish','readmit.publish','derive.publish','occurrence.publish')
    AND jsonb_path_exists(p.result->'data','$.**.candidate_id ? (@ == $candidate)',jsonb_build_object('candidate',cid::text));
  result:=jsonb_build_object('candidate',to_jsonb(c),'item',to_jsonb(it),'operation',to_jsonb(op),
   'receipt',CASE WHEN fr.id IS NULL THEN NULL ELSE to_jsonb(fr) END,'publication_operations',publications,
   'occurrences',(SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.id),'[]') FROM gnd.occurrence x WHERE x.candidate_id=cid));
 ELSIF variant='withdrawal' THEN
  PERFORM gnd.need(NOT EXISTS(SELECT 1 FROM jsonb_object_keys(i) k WHERE k NOT IN ('variant','case_id','candidate_id','operation_id')) AND i->>'case_id' IS NOT NULL AND i->>'candidate_id' IS NOT NULL,'transition_not_allowed','Exact withdrawal selectors required');
  cid:=(i->>'candidate_id')::uuid; caseid:=(i->>'case_id')::uuid;
  SELECT x.* INTO c FROM gnd.candidate x WHERE x.id=cid;
  SELECT x.* INTO w FROM gnd.withdrawal_case x WHERE x.id=caseid;
  PERFORM gnd.need(c.id IS NOT NULL AND w.id IS NOT NULL AND c.item_id=ANY(w.item_ids),'invalid_endpoint','Case/candidate unavailable');
  SELECT x.* INTO it FROM gnd.item x WHERE x.entity_id=c.item_id;
  SELECT x INTO batch FROM jsonb_array_elements(w.context->'batches') x WHERE x->>'candidate_id'=cid::text;
  PERFORM gnd.need(batch IS NOT NULL,'invalid_endpoint','Candidate absent from captured placement batches');
  IF i ? 'operation_id' THEN
   SELECT x.* INTO op FROM gnd.operation x WHERE x.id=(i->>'operation_id')::uuid;
   complete_applied:=coalesce(op.action='withdraw.complete' AND op.result->>'status'='applied'
    AND op.result->'data'->>'case_id'=caseid::text AND op.result->'data'->>'state'='complete',false);
  END IF;
  result:=jsonb_build_object('candidate',to_jsonb(c),'item',to_jsonb(it),'case',to_jsonb(w),
   'captured_batch',batch,'operation',to_jsonb(op),'completion_applied',complete_applied,
   'unfinished_batches',(SELECT coalesce(jsonb_agg(x.id ORDER BY x.id),'[]') FROM gnd.candidate x WHERE x.item_id=c.item_id AND x.state IN ('sealed','placed')),
   'occurrences',(SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.id),'[]') FROM gnd.occurrence x WHERE x.id IN(SELECT value::uuid FROM jsonb_array_elements_text(batch->'occurrence_ids'))),
   'leases',(SELECT coalesce(jsonb_agg(to_jsonb(l) ORDER BY l.occurrence_id),'[]') FROM gnd.path_lease l WHERE l.case_id=caseid AND l.occurrence_id IN(SELECT value::uuid FROM jsonb_array_elements_text(batch->'occurrence_ids'))),
   'live_owners',(SELECT coalesce(jsonb_agg(to_jsonb(live) ORDER BY live.id),'[]') FROM gnd.occurrence live JOIN gnd.content_revision cr ON cr.id=live.revision_id JOIN gnd.item holder ON holder.entity_id=cr.item_id AND holder.current_revision_id=cr.id AND holder.state='admitted' WHERE live.state IN ('pending','published') AND EXISTS(SELECT 1 FROM jsonb_array_elements(w.context->'occurrences') old WHERE old->>'candidate_id'=cid::text AND old->>'root_id'=live.root_id AND old->>'path_key'=live.path_key)),
   'required_holders',(SELECT coalesce(jsonb_agg(jsonb_build_object('holder_id',holder.entity_id,'member_key',rm.member_key,'child_item_id',rm.child_item_id,'child_revision_id',rm.child_revision_id) ORDER BY holder.entity_id,rm.member_key),'[]') FROM gnd.revision_member rm JOIN gnd.item holder ON holder.current_revision_id=rm.revision_id AND holder.state='admitted' WHERE rm.required AND rm.child_item_id=c.item_id AND NOT(holder.entity_id=ANY(w.item_ids))));
 ELSIF i ? 'directory_children' THEN
  PERFORM gnd.need((SELECT array_agg(k ORDER BY k) FROM jsonb_object_keys(i) k)=ARRAY['directory_children','variant']::text[] AND jsonb_typeof(i->'directory_children')='array' AND jsonb_array_length(i->'directory_children') BETWEEN 1 AND 256,'transition_not_allowed','Exact bounded directory child selectors required');
  FOR child IN SELECT x FROM jsonb_array_elements(i->'directory_children') x LOOP
   PERFORM gnd.need((SELECT array_agg(k ORDER BY k) FROM jsonb_object_keys(child) k)=ARRAY['item_id','revision_id']::text[] AND child->>'item_id' IS NOT NULL AND child->>'revision_id' IS NOT NULL,'transition_not_allowed','Exact directory child identity required');
   SELECT x.* INTO it FROM gnd.item x WHERE x.entity_id=(child->>'item_id')::uuid;
   PERFORM gnd.need(it.state='admitted' AND it.current_revision_id=(child->>'revision_id')::uuid,'invalid_endpoint','Directory child must be current admitted revision');
   childrows:=childrows||jsonb_build_array(jsonb_build_object('item',to_jsonb(it),
    'batches',(SELECT coalesce(jsonb_agg(to_jsonb(x)||jsonb_build_object(
      'occurrences',(SELECT coalesce(jsonb_agg(to_jsonb(o) ORDER BY o.id),'[]') FROM gnd.occurrence o WHERE o.candidate_id=x.id),
      'leases',(SELECT coalesce(jsonb_agg(to_jsonb(l) ORDER BY l.occurrence_id),'[]') FROM gnd.path_lease l JOIN gnd.occurrence o ON o.id=l.occurrence_id WHERE o.candidate_id=x.id)) ORDER BY x.id),'[]') FROM gnd.candidate x WHERE x.item_id=it.entity_id AND x.revision_id=it.current_revision_id AND x.state='published')));
  END LOOP;
  result:=jsonb_build_object('directory_children',childrows);
 ELSE
  PERFORM gnd.need(NOT EXISTS(SELECT 1 FROM jsonb_object_keys(i) k WHERE k NOT IN ('variant','item_id','revision_id','member_key','occurrence_id')) AND i->>'item_id' IS NOT NULL AND i->>'revision_id' IS NOT NULL AND i->>'occurrence_id' IS NOT NULL AND jsonb_typeof(i->'member_key')='string' AND length(i->>'member_key')>0,'transition_not_allowed','Exact member selectors required');
  itemid:=(i->>'item_id')::uuid; revid:=(i->>'revision_id')::uuid; occurrenceid:=(i->>'occurrence_id')::uuid;
  SELECT x.* INTO it FROM gnd.item x WHERE x.entity_id=itemid;
  SELECT x.* INTO occ FROM gnd.occurrence x WHERE x.id=occurrenceid AND x.revision_id=revid AND x.member_key=i->>'member_key';
  PERFORM gnd.need(it.entity_id IS NOT NULL AND occ.id IS NOT NULL AND EXISTS(SELECT 1 FROM gnd.content_revision x WHERE x.id=revid AND x.item_id=itemid),'invalid_endpoint','Exact item/revision/occurrence unavailable');
  SELECT x.* INTO member FROM gnd.revision_member x WHERE x.revision_id=revid AND x.member_key=occ.member_key;
  SELECT x.* INTO rep FROM gnd.representation x WHERE x.id=member.representation_id;
  SELECT x.* INTO c FROM gnd.candidate x WHERE x.id=occ.candidate_id;
  result:=jsonb_build_object('item',to_jsonb(it),'occurrence',to_jsonb(occ),'member',to_jsonb(member),
   'candidate',to_jsonb(c),
   'batch_occurrences',(SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.id),'[]') FROM gnd.occurrence x WHERE x.candidate_id=c.id),
   'batch_leases',(SELECT coalesce(jsonb_agg(to_jsonb(l) ORDER BY l.occurrence_id),'[]') FROM gnd.path_lease l JOIN gnd.occurrence x ON x.id=l.occurrence_id WHERE x.candidate_id=c.id),
   'representation',CASE WHEN rep.id IS NULL THEN NULL ELSE to_jsonb(rep) END,
   'current',it.state='admitted' AND it.current_revision_id=revid AND occ.state='published',
   'leases',(SELECT coalesce(jsonb_agg(to_jsonb(l)),'[]') FROM gnd.path_lease l WHERE l.occurrence_id=occurrenceid));
 END IF;
 RETURN jsonb_build_object('format','gnd.owner-snapshot.v1','variant',variant,'generation',generation,'data',result);
END $$;
ALTER FUNCTION gnd_api.owner_snapshot_v1(jsonb) OWNER TO gnd_owner;
REVOKE ALL ON FUNCTION gnd_api.owner_snapshot_v1(jsonb) FROM PUBLIC,gnd_application,gnd_receipt_importer;
GRANT EXECUTE ON FUNCTION gnd_api.owner_snapshot_v1(jsonb) TO gnd_inspector;
INSERT INTO gnd.schema_migration VALUES(9,'gnd.owner-snapshot.v1',clock_timestamp()) ON CONFLICT DO NOTHING;
COMMIT;

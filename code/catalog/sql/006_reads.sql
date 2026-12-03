BEGIN;
-- Convert precision-sensitive decimal output to text, preserving integral counters.
CREATE OR REPLACE FUNCTION gnd.public_json(v jsonb) RETURNS jsonb LANGUAGE plpgsql IMMUTABLE STRICT SET search_path=pg_catalog AS $$
#variable_conflict use_variable
DECLARE out jsonb; BEGIN CASE jsonb_typeof(v)
 WHEN 'object' THEN SELECT coalesce(jsonb_object_agg(key,gnd.public_json(value)),'{}') INTO out FROM jsonb_each(v);
 WHEN 'array' THEN SELECT coalesce(jsonb_agg(gnd.public_json(value) ORDER BY ord),'[]') INTO out FROM jsonb_array_elements(v) WITH ORDINALITY x(value,ord);
 WHEN 'number' THEN out:=CASE WHEN v::text ~ '[.eE]' THEN to_jsonb(v#>>'{}') ELSE v END;
 ELSE out:=v; END CASE; RETURN out; END $$;
CREATE OR REPLACE FUNCTION gnd.context(item uuid,bound integer) RETURNS jsonb LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
SELECT jsonb_build_object('entity',to_jsonb(e),'item',to_jsonb(it),'environment',to_jsonb(env),
 'parents',(WITH RECURSIVE p AS(SELECT x.*,1 depth FROM gnd.entity x WHERE x.id=e.parent_id UNION ALL SELECT x.*,p.depth+1 FROM gnd.entity x JOIN p ON x.id=p.parent_id WHERE p.depth<16) SELECT coalesce(jsonb_agg(to_jsonb(p) ORDER BY depth),'[]') FROM p),
 'siblings',(SELECT coalesce(jsonb_agg(to_jsonb(s)),'[]') FROM(SELECT x.* FROM gnd.entity x JOIN gnd.item si ON si.entity_id=x.id AND si.state='admitted' WHERE x.parent_id=e.parent_id AND x.id<>e.id ORDER BY x.name_key,x.id LIMIT bound)s),
 'children',(SELECT coalesce(jsonb_agg(to_jsonb(s)),'[]') FROM(SELECT x.* FROM gnd.entity x JOIN gnd.item ci ON ci.entity_id=x.id AND ci.state='admitted' WHERE x.parent_id=e.id OR EXISTS(SELECT 1 FROM gnd.revision_member cm WHERE cm.revision_id=it.current_revision_id AND cm.child_item_id=x.id AND cm.child_revision_id=ci.current_revision_id) ORDER BY x.name_key,x.id LIMIT bound)s),
 'content_times',(SELECT coalesce(jsonb_agg(to_jsonb(t) ORDER BY t.recorded_at,t.id),'[]') FROM gnd.content_time_assertion t WHERE t.item_id=it.entity_id AND t.revision_id=it.current_revision_id),
 'members',(SELECT coalesce(jsonb_agg(to_jsonb(s)),'[]') FROM(SELECT rm.* FROM gnd.revision_member rm WHERE rm.revision_id=it.current_revision_id ORDER BY member_key LIMIT bound)s),
 'occurrences',(SELECT coalesce(jsonb_agg(to_jsonb(s)),'[]') FROM(SELECT o.*,fr.imported_at last_verified_at FROM gnd.occurrence o LEFT JOIN gnd.file_receipt fr ON fr.id=o.verified_receipt_id WHERE o.revision_id=it.current_revision_id AND o.state='published' ORDER BY o.id LIMIT bound)s),
 'relations',(SELECT coalesce(jsonb_agg(to_jsonb(s)),'[]') FROM(SELECT r.* FROM gnd.relation r WHERE (r.source_id=e.id OR r.target_id=e.id) AND r.state='accepted' AND gnd.relation_applicable(r) ORDER BY r.id LIMIT bound)s),
 'coverage',jsonb_build_object('live_file_check',false,'parents_depth_limit',16,'per_group_limit',bound,'may_be_truncated',
 (SELECT count(*)>bound FROM gnd.revision_member rm WHERE rm.revision_id=it.current_revision_id) OR (SELECT count(*)>bound FROM gnd.relation r WHERE r.source_id=e.id OR r.target_id=e.id) OR (SELECT count(*)>bound FROM gnd.entity x WHERE x.parent_id=e.parent_id AND x.id<>e.id)))
FROM gnd.entity e JOIN gnd.item it ON it.entity_id=e.id AND it.state='admitted' JOIN gnd.environment env ON env.entity_id=it.environment_id WHERE e.id=item$$;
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
 ELSE RETURN QUERY SELECT c.id::text,''::text,to_jsonb(c)||jsonb_build_object('occurrences',(SELECT coalesce(jsonb_agg(to_jsonb(o)),'[]') FROM gnd.occurrence o WHERE o.revision_id=c.revision_id),'receipts',(SELECT coalesce(jsonb_agg(to_jsonb(r)),'[]') FROM gnd.file_receipt r WHERE r.candidate_id=c.id)) FROM gnd.candidate c WHERE c.id=(f->>'candidate_id')::uuid; END IF;
 WHEN 'operation.inspect' THEN RETURN QUERY SELECT o.id::text,''::text,to_jsonb(o) FROM gnd.operation o WHERE o.id=(f->>'operation_id')::uuid;
 WHEN 'history.list' THEN RETURN QUERY
 SELECT to_char(ev.recorded_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),ev.id::text,to_jsonb(ev) FROM gnd.lifecycle_event ev
 WHERE NOT(f ? 'subject_id') OR jsonb_path_exists(ev.subjects,'$.** ? (@ == $subject)',jsonb_build_object('subject',f->>'subject_id'));
 WHEN 'review.list' THEN RETURN QUERY
 SELECT r.id::text,''::text,to_jsonb(r)||jsonb_build_object('coverage',CASE WHEN r.state='disputed' THEN 'disputed' WHEN NOT gnd.relation_applicable(r) THEN 'stale_or_excluded' ELSE r.state END) FROM gnd.relation r WHERE (r.state<>'accepted' OR NOT gnd.relation_applicable(r)) AND (NOT(f ? 'environment_id') OR r.responsible_environment_id=(f->>'environment_id')::uuid);
 ELSE PERFORM gnd.refuse('transition_not_allowed','Unknown read API'); END CASE; END $$;
CREATE OR REPLACE FUNCTION gnd.read(action text,req jsonb) RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog AS $$
#variable_conflict use_variable
DECLARE i jsonb:=req->'input'; f jsonb:=coalesce(i->'filters','{}'); bound integer:=coalesce((i->>'limit')::integer,100); generation bigint; cursor jsonb:=i->'cursor'; ordering text; page jsonb; next_cursor jsonb; n integer; last1 text; last2 text; coverage jsonb; detail text; stats jsonb;
BEGIN
 PERFORM gnd.envelope(req,false); PERFORM pg_advisory_xact_lock_shared(731194,1);
 SELECT cs.generation INTO generation FROM gnd.catalog_state cs WHERE singleton;
 BEGIN
 PERFORM gnd.need(jsonb_typeof(f)='object' AND bound BETWEEN 1 AND 500 AND NOT EXISTS(SELECT 1 FROM jsonb_object_keys(i) k WHERE k NOT IN ('filters','limit','generation','order','cursor')),'transition_not_allowed','Unsupported read input/limit');
 ordering:=CASE action WHEN 'inventory.search' THEN 'name_key,id' WHEN 'history.list' THEN 'recorded_at,id' WHEN 'assessment.queue' THEN 'name_key,binding' ELSE 'id' END;
 PERFORM gnd.need(NOT(i ? 'order') OR i->>'order'=ordering,'transition_not_allowed','Unsupported order');
 PERFORM gnd.need(NOT(i ? 'generation') OR (i->>'generation')::bigint=generation,'cursor_stale','Catalog generation changed');
 IF cursor IS NOT NULL THEN
 PERFORM gnd.need(cursor->>'api'=action||'.v1' AND cursor->'filters'=f AND cursor->>'order'=ordering AND (cursor->>'generation')::bigint=generation AND jsonb_typeof(cursor->'last_key')='array' AND jsonb_array_length(cursor->'last_key')=2,'cursor_stale','Cursor binding or generation changed');
 END IF;
 PERFORM gnd.need(NOT EXISTS(SELECT 1 FROM jsonb_object_keys(f) k WHERE NOT(CASE action
 WHEN 'inventory.search' THEN k IN ('environment_id','kind','name_prefix') WHEN 'item.context' THEN k='item_id' WHEN 'relation.neighbors' THEN k='item_id'
 WHEN 'assessment.queue' THEN k IN ('environment_id','mandatory_only') WHEN 'candidate.inspect' THEN k IN ('candidate_id','case_id') WHEN 'operation.inspect' THEN k='operation_id' WHEN 'history.list' THEN k='subject_id' WHEN 'review.list' THEN k='environment_id' ELSE false END)),'transition_not_allowed','Unsupported filter');
 WITH selected AS(SELECT r.* FROM gnd.read_rows(action,f,bound) r WHERE cursor IS NULL OR (r.key1 COLLATE "C",r.key2 COLLATE "C")>((cursor->'last_key'->>0) COLLATE "C",(cursor->'last_key'->>1) COLLATE "C") ORDER BY r.key1 COLLATE "C",r.key2 COLLATE "C" LIMIT bound+1), numbered AS(SELECT *,row_number() OVER(ORDER BY key1 COLLATE "C",key2 COLLATE "C") rn FROM selected)
 SELECT coalesce(jsonb_agg(data ORDER BY rn) FILTER(WHERE rn<=bound),'[]'),count(*),max(key1) FILTER(WHERE rn=bound),max(key2) FILTER(WHERE rn=bound) INTO page,n,last1,last2 FROM numbered;
 IF n>bound THEN next_cursor:=jsonb_build_object('api',action||'.v1','filters',f,'order',ordering,'last_key',jsonb_build_array(last1,last2),'generation',generation); END IF;
 coverage:=jsonb_build_object('live_file_check',false,'scope','admitted_published','generation_bound',true);
 IF action IN ('candidate.inspect','operation.inspect','history.list','review.list') THEN coverage:=coverage||jsonb_build_object('scope','explicit_history_admin'); END IF;
 IF action='relation.neighbors' THEN coverage:=coverage||jsonb_build_object('excluded_relation_count',(SELECT count(*) FROM gnd.relation r WHERE (r.source_id=(f->>'item_id')::uuid OR r.target_id=(f->>'item_id')::uuid) AND (r.state<>'accepted' OR NOT gnd.relation_applicable(r)))); END IF;
 IF action='operation.inspect' THEN coverage:=coverage||jsonb_build_object('operation_ledger_token',(SELECT coalesce(max(ledger_sequence),0) FROM gnd.operation)); END IF;
 IF action='inventory.search' THEN
 SELECT jsonb_build_object('logical_items',count(DISTINCT it.entity_id),'occurrences',count(DISTINCT o.id),'distinct_representations',count(DISTINCT rp.id),'unique_media_bytes',coalesce((SELECT sum(q.byte_length) FROM(SELECT DISTINCT rr.id,rr.byte_length FROM gnd.item ii JOIN gnd.revision_member mm ON mm.revision_id=ii.current_revision_id JOIN gnd.representation rr ON rr.id=mm.representation_id WHERE ii.state='admitted') q),0)) INTO stats
 FROM gnd.item it LEFT JOIN gnd.occurrence o ON o.revision_id=it.current_revision_id AND o.state='published' LEFT JOIN gnd.revision_member rm ON rm.revision_id=it.current_revision_id AND rm.member_key=o.member_key LEFT JOIN gnd.representation rp ON rp.id=rm.representation_id WHERE it.state='admitted';
 coverage:=coverage||jsonb_build_object('statistics_scope','all_admitted_catalog'); END IF;
 RETURN gnd.public_json(gnd.response(NULL,'found',jsonb_build_object('items',page,'next_cursor',next_cursor,'truncated',n>bound,'statistics',stats),'{}',NULL,coverage));
 EXCEPTION WHEN SQLSTATE 'GN001' THEN GET STACKED DIAGNOSTICS detail=PG_EXCEPTION_DETAIL; RETURN gnd.response(NULL,'rejected','{}','{}',detail::jsonb);
 WHEN invalid_text_representation OR numeric_value_out_of_range OR invalid_parameter_value THEN RETURN gnd.response(NULL,'rejected','{}','{}',jsonb_build_object('code','transition_not_allowed','message','Malformed read input','details',jsonb_build_object('sqlstate',SQLSTATE)));
 END; END $$;
DO $$ DECLARE action text; name text; BEGIN FOREACH action IN ARRAY ARRAY['inventory.search','item.context','relation.neighbors','assessment.queue','candidate.inspect','operation.inspect','history.list','review.list'] LOOP
 name:=replace(action,'.','_')||'_v1'; EXECUTE format('CREATE OR REPLACE FUNCTION gnd_api.%I(req jsonb) RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog SET timezone=''UTC'' AS %L',name,'SELECT gnd.read('||quote_literal(action)||',req)'); END LOOP; END $$;
INSERT INTO gnd.schema_migration VALUES(6,'gnd.candidate.contract.1',clock_timestamp()) ON CONFLICT DO NOTHING;
COMMIT;

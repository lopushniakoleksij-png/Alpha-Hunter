WITH t AS (
 SELECT c.oid,c.relname,c.relowner,c.relacl,c.relrowsecurity,c.relforcerowsecurity
 FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace
 WHERE n.nspname='public' AND c.relname LIKE 'alpha_hunter_%' AND c.relkind IN ('r','p')
), f AS (
 SELECT md5(relname) AS k, md5(pg_get_userbyid(relowner)::text) AS owner_hash, md5(jsonb_build_array(relrowsecurity,relforcerowsecurity)::text) AS rls_hash, relacl IS NULL AS acl_null,
 md5(COALESCE((SELECT jsonb_agg(jsonb_build_array(CASE WHEN a.grantee=0 THEN NULL ELSE pg_get_userbyid(a.grantee)::text END,pg_get_userbyid(a.grantor),a.privilege_type,a.is_grantable) ORDER BY a.grantee=0,pg_get_userbyid(a.grantee)::text COLLATE "C",pg_get_userbyid(a.grantor)::text COLLATE "C",a.privilege_type COLLATE "C",a.is_grantable) FROM aclexplode(COALESCE(t.relacl,acldefault('r',t.relowner))) a),'[]'::jsonb)::text) AS grants_hash
 FROM t
) SELECT count(*) AS tables, count(*) FILTER (WHERE acl_null) AS null_acl_tables, md5(string_agg(k||':'||owner_hash,E'\n' ORDER BY k COLLATE "C")) AS owner_digest, md5(string_agg(k||':'||rls_hash,E'\n' ORDER BY k COLLATE "C")) AS rls_digest, md5(string_agg(k||':'||grants_hash,E'\n' ORDER BY k COLLATE "C")) AS grants_digest, md5(string_agg(k||':'||acl_null::text,E'\n' ORDER BY k COLLATE "C")) AS null_acl_digest FROM f;

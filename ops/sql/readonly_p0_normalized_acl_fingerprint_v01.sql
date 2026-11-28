-- Metadata only. Canonical comparison independent of ACL array order.
WITH t AS (
 SELECT c.oid,c.relname,c.relowner,c.relacl,c.relrowsecurity,c.relforcerowsecurity
 FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace
 WHERE n.nspname='public' AND c.relname LIKE 'alpha_hunter_%' AND c.relkind IN ('r','p')
), f AS (
 SELECT t.relname, pg_catalog.md5(jsonb_build_array(pg_catalog.pg_get_userbyid(t.relowner),t.relrowsecurity,t.relforcerowsecurity,t.relacl IS NULL,
 COALESCE((SELECT jsonb_agg(jsonb_build_array(CASE WHEN a.grantee=0 THEN NULL ELSE pg_catalog.pg_get_userbyid(a.grantee)::text END,pg_catalog.pg_get_userbyid(a.grantor),a.privilege_type,a.is_grantable) ORDER BY a.grantee=0,pg_catalog.pg_get_userbyid(a.grantee)::text COLLATE "C",pg_catalog.pg_get_userbyid(a.grantor)::text COLLATE "C",a.privilege_type COLLATE "C",a.is_grantable) FROM pg_catalog.aclexplode(COALESCE(t.relacl,pg_catalog.acldefault('r',t.relowner))) a),'[]'::jsonb))::text) AS digest
 FROM t
) SELECT count(*) AS tables,md5(string_agg(relname||':'||digest,E'\n' ORDER BY relname COLLATE "C")) AS normalized_acl_digest FROM f;
SELECT count(*) AS memberships, md5(coalesce(string_agg(jsonb_build_array(r.rolname,m.rolname,g.rolname,a.admin_option,a.inherit_option,a.set_option)::text,E'\n' ORDER BY r.rolname COLLATE "C",m.rolname COLLATE "C",g.rolname COLLATE "C"),'')) AS membership_digest FROM pg_catalog.pg_auth_members a JOIN pg_catalog.pg_roles r ON r.oid=a.roleid JOIN pg_catalog.pg_roles m ON m.oid=a.member JOIN pg_catalog.pg_roles g ON g.oid=a.grantor;

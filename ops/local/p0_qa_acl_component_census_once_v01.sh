#!/usr/bin/env bash
# One-shot read-only SQL census of restored v03 volume; no initdb or restore.
set -Eeuo pipefail
set +x
umask 077
[[ $# == 1 && "$1" == --approve-acl-component-census ]]
[[ "${CODESPACES:-}" == true && "${GITHUB_ACTIONS:-}" != true && "$(git branch --show-current)" == fix/supabase-write-timeout-qa ]]
exec </dev/null
old=ah-p0-logical-restore-20261128-v03
vol=ah-p0-logical-restore-data-20261128-v03
name=ah-p0-acl-component-census-20261128-v01
root="$HOME/.alpha-hunter-private-dbqa"
[[ -d "$root" && ! -L "$root" && "$(stat -c %a "$root")" == 700 ]]
for c in alpha-hunter-private-postgres17-qa ah-p0-third-catalog-port-corrected-once ah-p0-logical-restore-20261128-v01 ah-p0-logical-restore-20261128-v02 ah-p0-acl-census-20261128-v01 "$old"; do
  [[ "$(docker inspect --format '{{.State.Status}}' "$c")" == exited ]]
done
[[ -z "$(docker ps -q --filter volume="$vol")" ]]
if docker container inspect "$name" >/dev/null 2>&1; then echo QA_ACL_CENSUS=ALREADY_ATTEMPTED; exit 2; fi
id=$(docker inspect --format '{{.Image}}' "$old")
[[ "$id" == "$(docker image inspect --format '{{.Id}}' public.ecr.aws/supabase/postgres:17.6.1.156)" ]]
docker inspect "$old" | python3 -c 'import json,sys; x=json.load(sys.stdin)[0]; assert x["State"]["ExitCode"]==0 and x["HostConfig"]["NetworkMode"]=="none"; m=[a for a in x["Mounts"] if a["Type"]!="tmpfs"]; assert len(m)==1 and m[0]["Type"]=="volume" and m[0]["Name"]==sys.argv[1] and m[0]["Destination"]=="/var/lib/postgresql/data"' "$vol"
logs=$(mktemp -d "$root/p0_acl_component_census_XXXXXXXX")
git show d732013db1d9928fd16dcfbcb93edeb954d69da1:ops/sql/readonly_p0_acl_component_fingerprint_v01.sql >"$logs/query.sql"
created=0
finish() {
  rc=$?
  trap - EXIT
  set +e
  if [[ "$created" == 1 ]]; then
    if [[ "$(docker inspect --format '{{.State.Running}}' "$name")" == true ]]; then docker stop --time 45 "$name" >"$logs/stop.log" 2>&1; fi
    docker logs "$name" >"$logs/server.log" 2>&1
    if [[ "$(docker inspect --format '{{.State.Status}}|{{.State.ExitCode}}' "$name")" == 'exited|0' ]] && grep -q 'database system is shut down' "$logs/server.log"; then echo QA_ACL_SERVER=SHUT_DOWN; else echo QA_ACL_SERVER=SHUTDOWN_REVIEW_REQUIRED; rc=2; fi
  fi
  echo QA_RELEASE=NO_GO
  [[ "$rc" == 0 ]] || echo QA_ACL_CENSUS=BLOCKED
  exit "$rc"
}
trap finish EXIT
docker create --name "$name" --pull=never --network none --read-only --user postgres --cap-drop ALL --security-opt no-new-privileges --restart no --stop-signal SIGINT --pids-limit 128 --memory 1g --cpus 1 --tmpfs /tmp:rw,nosuid,nodev,mode=1777,size=64m --mount "type=volume,source=$vol,target=/var/lib/postgresql/data,volume-nocopy" --entrypoint postgres "$id" -D /var/lib/postgresql/data/pgdata -c listen_addresses= -c unix_socket_directories=/tmp -c port=5432 -c shared_preload_libraries=pg_cron,pg_net,pg_stat_statements -c cron.database_name=postgres -c cron.launch_active_jobs=off -c pg_net.database_name=postgres -c max_worker_processes=0 -c archive_mode=off -c default_transaction_read_only=on >"$logs/create.log" 2>&1
created=1
docker inspect "$name" | python3 -c 'import json,sys; x=json.load(sys.stdin)[0]; h=x["HostConfig"]; m=[a for a in x["Mounts"] if a["Type"]!="tmpfs"]; assert h["NetworkMode"]=="none" and h["ReadonlyRootfs"] and not h["Privileged"] and not h.get("PortBindings") and len(m)==1 and m[0]["Type"]=="volume" and m[0]["Name"]==sys.argv[1] and m[0]["Destination"]=="/var/lib/postgresql/data"' "$vol"
docker start "$name" >"$logs/start.log" 2>&1
q() { docker exec "$name" psql -X -qAt -F '|' -v ON_ERROR_STOP=1 -h /tmp -p 5432 -U supabase_admin -d postgres "$@" </dev/null; }
ready=0
for i in $(seq 1 60); do
  if q -c 'SELECT 1' >"$logs/ready.log" 2>&1 && grep -Fxq 1 "$logs/ready.log"; then ready=1; break; fi
  [[ "$(docker inspect --format '{{.State.Running}}' "$name")" == true ]] || break
  sleep 2
done
[[ "$ready" == 1 ]]
[[ "$(q -c "SELECT current_setting('transaction_read_only')||'|'||current_setting('listen_addresses')||'|'||current_setting('cron.launch_active_jobs')||'|'||current_setting('max_worker_processes')" 2>"$logs/settings.err")" == 'on||off|0' ]]
echo QA_SQL_READ_ONLY=PASS
{ echo 'BEGIN READ ONLY;'; cat "$logs/query.sql"; echo 'COMMIT;'; } | docker exec -i "$name" psql -X -qAt -F '|' -v ON_ERROR_STOP=1 -h /tmp -p 5432 -U supabase_admin -d postgres >"$logs/result.txt" 2>"$logs/query.err"
python3 - "$logs/result.txt" <<'PY'
import re,sys
from pathlib import Path
a=Path(sys.argv[1]).read_text().splitlines()
assert len(a)==1
v=a[0].split('|')
assert len(v)==6 and v[0]=='128' and v[1].isdigit()
assert all(re.fullmatch(r'[0-9a-f]{32}',x) for x in v[2:])
expected=['0','4ef983f21f6a6f5bc994b371441871d7','935a50cf385b475819650c96b8b40a6b','9f7a725832cf9d67cc76a4c84a13a75c','33e574785859384a3d44acb615a00098']
labels=['NULL_ACL_COUNT','TABLE_OWNERS','RLS_FLAGS','GRANT_TUPLES','NULL_ACL_IDENTITIES']
for label,actual,reference in zip(labels,v[1:],expected):
    print('QA_'+label+'='+('MATCH' if actual==reference else 'MISMATCH'))
print('QA_NULL_ACL_TABLES='+v[1])
print('QA_COMPONENT_COMPARISON=COMPLETE')
PY
echo QA_ACL_CENSUS=COMPLETE

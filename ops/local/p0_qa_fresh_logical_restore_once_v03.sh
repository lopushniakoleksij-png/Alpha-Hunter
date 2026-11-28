#!/usr/bin/env bash
# Separate one-shot corrected restore. Invoke from file or bash -c, never bash -s.
# v03 matches source bootstrap OID 10 identity; preserve both prior attempts.
set -Eeuo pipefail
set +x
umask 077
[[ $# == 1 && "$1" == --approve-bootstrap-matched-restore ]] || { echo QA_RESTORE=APPROVAL_REQUIRED; exit 2; }
[[ "${CODESPACES:-}" == true && "${GITHUB_ACTIONS:-}" != true && "$(git branch --show-current)" == fix/supabase-write-timeout-qa ]] || { echo QA_RESTORE=WRONG_ENVIRONMENT; exit 2; }
base="$HOME/.alpha-hunter-private-dbqa"
[[ -d "$base" && ! -L "$base" && "$(stat -c %a "$base")" == 700 ]]
image=public.ecr.aws/supabase/postgres:17.6.1.156
original=alpha-hunter-private-postgres17-qa
third=ah-p0-third-catalog-port-corrected-once
previous=ah-p0-logical-restore-20261128-v01
previous_vol=ah-p0-logical-restore-data-20261128-v01
previous2=ah-p0-logical-restore-20261128-v02
previous2_vol=ah-p0-logical-restore-data-20261128-v02
name=ah-p0-logical-restore-20261128-v03
vol=ah-p0-logical-restore-data-20261128-v03
mount="type=volume,source=$vol,target=/var/lib/postgresql/data,volume-nocopy"
expected_archive=81596ea92f7ad4e08a9ce073c26e003013f5944471371c40de1004ef1fb3be49
source_ref=94082a0257a2bcefb7cce30ff7c17691adf0091c
phase=preflight
created=0
orig_state=$(docker inspect --format '{{.Id}}|{{.State.Status}}|{{.State.FinishedAt}}|{{.HostConfig.NetworkMode}}' "$original")
[[ "$orig_state" == *'|exited|'*'|none' ]]
[[ "$(docker inspect --format '{{.State.Status}}' "$third")" == exited ]]
previous_state=$(docker inspect --format '{{.Id}}|{{.State.Status}}|{{.State.FinishedAt}}|{{.State.ExitCode}}' "$previous")
[[ "$previous_state" == *'|exited|'*'|0' ]]
docker volume inspect "$previous_vol" >/dev/null
previous2_state=$(docker inspect --format '{{.Id}}|{{.State.Status}}|{{.State.FinishedAt}}|{{.State.ExitCode}}' "$previous2")
[[ "$previous2_state" == *'|exited|'*'|0' ]]
docker volume inspect "$previous2_vol" >/dev/null
if docker container inspect "$name" >/dev/null 2>&1 || docker volume inspect "$vol" >/dev/null 2>&1; then
  echo QA_RESTORE=ALREADY_ATTEMPTED_DO_NOT_RETRY; exit 2
fi
mapfile -d '' -t archives < <(find "$base" -mindepth 2 -maxdepth 2 -type f -name production_schema.dump -print0)
[[ "${#archives[@]}" == 1 ]]
archive="${archives[0]}"
dir="$(dirname "$archive")"
roles="$dir/production_roles_no_passwords.sql"
manifest="$dir/sha256-local.txt"
logdir=$(mktemp -d "$base/p0_logical_restore_XXXXXXXX")
chmod 700 "$logdir"
private_file() { [[ -f "$1" && ! -L "$1" && "$(stat -c %a "$1")" == 600 ]]; }
custody() {
  [[ "$(docker inspect --format '{{.Id}}|{{.State.Status}}|{{.State.FinishedAt}}|{{.HostConfig.NetworkMode}}' "$original")" == "$orig_state" ]] || return 1
  [[ "$(docker inspect --format '{{.State.Status}}' "$third")" == exited ]] || return 1
  [[ "$(docker inspect --format '{{.Id}}|{{.State.Status}}|{{.State.FinishedAt}}|{{.State.ExitCode}}' "$previous")" == "$previous_state" ]] || return 1
  docker volume inspect "$previous_vol" >/dev/null || return 1
  [[ "$(docker inspect --format '{{.Id}}|{{.State.Status}}|{{.State.FinishedAt}}|{{.State.ExitCode}}' "$previous2")" == "$previous2_state" ]] || return 1
  docker volume inspect "$previous2_vol" >/dev/null || return 1
  [[ -d "$dir" && ! -L "$dir" && "$(stat -c %a "$dir")" == 700 ]] || return 1
  for f in "$archive" "$roles" "$manifest"; do private_file "$f" || return 1; done
  [[ "$(sha256sum "$archive" | cut -d ' ' -f1)" == "$expected_archive" ]] || return 1
  (cd "$dir" && sha256sum --check --status sha256-local.txt) || return 1
  local b h first="" count=0
  for b in "$base"/p0_original_stopped_cluster_*; do
    [[ -d "$b" && ! -L "$b" && "$(stat -c %a "$b")" == 700 ]] || return 1
    private_file "$b/pgdata_original_stopped.tar" || return 1
    private_file "$b/pgdata_original_stopped.sha256" || return 1
    (cd "$b" && sha256sum --check --status pgdata_original_stopped.sha256) || return 1
    h=$(sha256sum "$b/pgdata_original_stopped.tar" | cut -d ' ' -f1) || return 1
    [[ -z "$first" || "$h" == "$first" ]] || return 1
    first="$h"; count=$((count+1))
  done
  [[ "$count" -ge 2 ]]
}
finish() {
  local rc=$?
  trap - EXIT
  set +e
  if [[ "$created" == 1 ]]; then
    if [[ "$(docker inspect --format '{{.State.Running}}' "$name" 2>/dev/null)" == true ]]; then
      docker stop --time 45 "$name" >>"$logdir/stop.log" 2>&1
    fi
    docker logs "$name" >"$logdir/server.log" 2>&1
    if [[ "$(docker inspect --format '{{.State.Status}}' "$name" 2>/dev/null)" == exited ]]; then
      echo QA_FRESH_CONTAINER=STOPPED
    else
      echo QA_FRESH_CONTAINER=STOP_NOT_VERIFIED; rc=2
    fi
  fi
  if custody >"$logdir/final-custody.log" 2>&1; then
    echo QA_ORIGINAL_AND_BACKUP_CUSTODY=PASS
  else
    echo QA_ORIGINAL_AND_BACKUP_CUSTODY=REVIEW_REQUIRED; rc=2
  fi
  echo QA_PRIVATE_LOGS=RETAINED_LOCALLY
  echo QA_BENCHMARKS=NOT_PERFORMED
  echo QA_RELEASE=NO_GO
  if [[ "$phase" != completed && "$rc" == 0 ]]; then rc=2; fi
  if [[ "$rc" != 0 ]]; then echo "QA_RESTORE=BLOCKED_PHASE_$phase"; else echo QA_RESTORE=COMPLETED_SCOPED_CHECK_ONLY; fi
  exit "$rc"
}
trap finish EXIT
# Guard against a subprocess consuming the shell program from stdin.
exec </dev/null
echo QA_PRODUCTION_CONNECTION=NONE
echo QA_ORIGINAL_SERVER_RESTART=NO
custody >"$logdir/preflight.log" 2>&1
echo QA_ARCHIVE_AND_BACKUPS=PASS
phase=role_file_preflight
# Only skip the duplicate creation of the role already created by initdb.
# Preserve all original ALTER ROLE and GRANT clauses byte-for-byte.
python3 - "$roles" "$logdir/roles-local.sql" <<'PY'
import re, sys
from pathlib import Path
src=Path(sys.argv[1]).read_bytes()
lines=src.splitlines(keepends=True)
assert len(lines)>=125
assert re.search(rb'\bGRANTED BY\s+(?:"supabase_admin"|supabase_admin)\s*;',lines[124],re.I), 'Unexpected grantor at failed line'
pat=re.compile(rb'^[ \t]*CREATE ROLE (?:"supabase_admin"|supabase_admin);[ \t]*(?:\r?\n)?[[ "$(df -Pk "$base" | awk 'NR==2 {print $4}')" -ge 2097152 ]]
id=$(docker image inspect --format '{{.Id}}' "$image")
[[ "$id" =~ ^sha256:[0-9a-f]{64}$ ]]
docker image inspect "$id" | python3 -c 'import json,sys; x=json.load(sys.stdin)[0]; assert set((x["Config"].get("Volumes") or {}).keys()) <= {"/var/lib/postgresql/data"}'
docker run --rm -i --pull=never --network none --read-only --cap-drop ALL --security-opt no-new-privileges --entrypoint pg_restore "$id" --list <"$archive" >"$logdir/toc.txt" 2>"$logdir/toc.err"
awk '/ TABLE public alpha_hunter_/ {t++} / TABLE DATA | MATERIALIZED VIEW DATA | SEQUENCE SET | BLOBS? | LARGE OBJECT DATA / {d++} END {exit !(t==128 && d==0)}' "$logdir/toc.txt"
echo QA_SCHEMA_ONLY_TOC=PASS
# Create only a fresh named local volume; never attach any original storage.
phase=volume
docker volume create "$vol" >"$logdir/volume.log" 2>&1
docker run --rm --pull=never --network none --read-only --user 0:0 --cap-drop ALL --cap-add CHOWN --security-opt no-new-privileges --mount "$mount" --entrypoint /bin/sh "$id" -ceu 'mkdir -m 700 /var/lib/postgresql/data/pgdata; chown "$(id -u postgres):$(id -g postgres)" /var/lib/postgresql/data/pgdata' >"$logdir/volume-init.log" 2>&1
phase=container
docker create --name "$name" --pull=never --network none --read-only --user postgres --cap-drop ALL --security-opt no-new-privileges --restart no --stop-signal SIGINT --pids-limit 128 --memory 1g --cpus 1 --tmpfs /tmp:rw,nosuid,nodev,mode=1777,size=64m --mount "$mount" --entrypoint /bin/sh "$id" -ceu '
  initdb -D /var/lib/postgresql/data/pgdata -U supabase_admin -A trust --encoding=UTF8 --locale-provider=icu --icu-locale=en-US --locale=en_US.UTF-8
  exec postgres -D /var/lib/postgresql/data/pgdata -c listen_addresses= -c unix_socket_directories=/tmp -c port=5432 -c shared_preload_libraries=pg_cron,pg_net,pg_stat_statements -c cron.database_name=postgres -c cron.launch_active_jobs=off -c pg_net.database_name=postgres -c max_worker_processes=0 -c archive_mode=off
' >"$logdir/container-create.log" 2>&1
created=1
docker inspect "$name" | python3 -c 'import json,sys; x=json.load(sys.stdin)[0]; h=x["HostConfig"]; m=[v for v in x["Mounts"] if v["Type"]!="tmpfs"]; assert h["NetworkMode"]=="none" and h["ReadonlyRootfs"] and not h["Privileged"] and not h.get("PortBindings") and h["RestartPolicy"]["Name"]=="no" and "ALL" in h["CapDrop"] and x["Config"]["User"]=="postgres" and len(m)==1 and m[0]["Type"]=="volume" and m[0]["Name"]==sys.argv[1] and m[0]["Destination"]=="/var/lib/postgresql/data"' "$vol"
echo QA_RUNTIME_ISOLATION=PASS
phase=start
docker start "$name" >"$logdir/start.log" 2>&1
sql() { docker exec -i "$name" psql -X -qAt -F '|' -v ON_ERROR_STOP=1 -h /tmp -p 5432 -U supabase_admin -d postgres "$@"; }
sql_cmd() { docker exec "$name" psql -X -qAt -F '|' -v ON_ERROR_STOP=1 -h /tmp -p 5432 -U supabase_admin -d postgres "$@" </dev/null; }
ready=0
phase=readiness
for i in $(seq 1 60); do
  if sql_cmd -c 'SELECT 1' >"$logdir/ready.log" 2>&1 && grep -Fxq 1 "$logdir/ready.log"; then ready=1; break; fi
  [[ "$(docker inspect --format '{{.State.Running}}' "$name")" == true ]] || break
  sleep 2
done
[[ "$ready" == 1 ]]
phase=runtime_settings
[[ "$(sql_cmd -c "SELECT current_setting('listen_addresses') || '|' || current_setting('cron.launch_active_jobs') || '|' || current_setting('max_worker_processes')" 2>"$logdir/settings.err")" == '|off|0' ]]
echo QA_OFFLINE_SERVER=READY_CRON_DISABLED
phase=bootstrap_identity
[[ "$(sql_cmd -c \"SELECT rolname || '|' || rolsuper::text FROM pg_catalog.pg_roles WHERE oid=10\" 2>\"$logdir/bootstrap.err\")" == 'supabase_admin|true' ]]
echo QA_BOOTSTRAP_IDENTITY=MATCH
phase=roles
sql --single-transaction -f - <"$logdir/roles-local.sql" >"$logdir/roles.log" 2>&1
sql_cmd -c 'ALTER DATABASE postgres OWNER TO postgres' >"$logdir/db-owner.log" 2>&1
echo QA_ROLE_RESTORE=PASS
# Explicitly retain role membership evidence privately; production parity remains separate.
sql_cmd -c "SELECT count(*) FROM pg_catalog.pg_auth_members" >"$logdir/role-membership-count.txt" 2>"$logdir/role-membership.err"
phase=schema
docker exec -i "$name" pg_restore --schema-only --exit-on-error --single-transaction --no-tablespaces -h /tmp -p 5432 -U supabase_admin -d postgres <"$archive" >"$logdir/restore.log" 2>&1
echo QA_SCHEMA_RESTORE=PASS
phase=catalog
for entry in readonly_stage2_structural_fingerprint_v01.sql readonly_p0_private_function_catalog_fingerprint_v01.sql; do
  { echo 'BEGIN READ ONLY;'; git show "$source_ref:ops/sql/$entry"; echo; echo 'COMMIT;'; } | sql >"$logdir/$entry.out" 2>"$logdir/$entry.err"
done
python3 - "$logdir" <<'PY'
from pathlib import Path
import sys
p=Path(sys.argv[1])
s=(p/'readonly_stage2_structural_fingerprint_v01.sql.out').read_text().splitlines()
f=(p/'readonly_p0_private_function_catalog_fingerprint_v01.sql.out').read_text().splitlines()
expected='128|128|3012|360|0|131|108|36|21|c802a3e3d96d620a20adc8c3af350472|5a7e8cbe8b8450677f6be84a77caaa6e|5c5b202307ef6bb57b4a9b08082c2a1e|c9785c793fa51a732c2edc96ba22c7eb'
ext={'http|1.6|extensions','pg_cron|1.6.4|pg_catalog','pg_net|0.20.4|extensions','pg_stat_statements|1.11|extensions','pgcrypto|1.3|extensions','plpgsql|1.0|pg_catalog','supabase_vault|0.3.1|vault','uuid-ossp|1.1|extensions'}
func={'private|110|65|110|8fae5afad12f3040d30d0416cbfd9be1','public|10|5|10|a75b1d2ed683766dbd5ffa3830f7f087','0|0|'}
assert s and len(s[0].split('|'))==13
fields=s[0].split('|')
assert all(x.isdigit() for x in fields[:9])
print('QA_APPLICATION_TABLES='+fields[0])
print('QA_APPLICATION_TRIGGERS='+fields[5])
print('QA_APPLICATION_INDEXES='+fields[3])
checks={'STRUCTURAL_FINGERPRINT':s[0]==expected,'EXTENSION_IDENTITIES':set(s[1:])==ext,'FUNCTION_CUSTODY':set(f)==func}
for k,v in checks.items(): print('QA_'+k+'='+('MATCH' if v else 'MISMATCH'))
print('QA_REFERENCE_CATALOG_MATCH='+('YES' if all(checks.values()) else 'NO_REVIEW_REQUIRED'))
sys.exit(0 if all(checks.values()) else 3)
PY
phase=completed
echo QA_LOGICAL_RESTORE_AND_SCOPED_CATALOG_CHECK=COMPLETE
# EXIT trap always stops the new server and verifies original/backup custody.
,re.I)
idx=[i for i,line in enumerate(lines) if pat.fullmatch(line)]
assert len(idx)==1, 'Expected one exact bootstrap CREATE ROLE statement'
lines[idx[0]]=b'-- Bootstrap role already created by initdb.\n'
Path(sys.argv[2]).write_bytes(b''.join(lines))
print('QA_ROLE_FILE_ADAPTATION=ONE_DUPLICATE_CREATE_ONLY')
PY
[[ "$(df -Pk "$base" | awk 'NR==2 {print $4}')" -ge 2097152 ]]
id=$(docker image inspect --format '{{.Id}}' "$image")
[[ "$id" =~ ^sha256:[0-9a-f]{64}$ ]]
docker image inspect "$id" | python3 -c 'import json,sys; x=json.load(sys.stdin)[0]; assert set((x["Config"].get("Volumes") or {}).keys()) <= {"/var/lib/postgresql/data"}'
docker run --rm -i --pull=never --network none --read-only --cap-drop ALL --security-opt no-new-privileges --entrypoint pg_restore "$id" --list <"$archive" >"$logdir/toc.txt" 2>"$logdir/toc.err"
awk '/ TABLE public alpha_hunter_/ {t++} / TABLE DATA | MATERIALIZED VIEW DATA | SEQUENCE SET | BLOBS? | LARGE OBJECT DATA / {d++} END {exit !(t==128 && d==0)}' "$logdir/toc.txt"
echo QA_SCHEMA_ONLY_TOC=PASS
# Create only a fresh named local volume; never attach any original storage.
phase=volume
docker volume create "$vol" >"$logdir/volume.log" 2>&1
docker run --rm --pull=never --network none --read-only --user 0:0 --cap-drop ALL --cap-add CHOWN --security-opt no-new-privileges --mount "$mount" --entrypoint /bin/sh "$id" -ceu 'mkdir -m 700 /var/lib/postgresql/data/pgdata; chown "$(id -u postgres):$(id -g postgres)" /var/lib/postgresql/data/pgdata' >"$logdir/volume-init.log" 2>&1
phase=container
docker create --name "$name" --pull=never --network none --read-only --user postgres --cap-drop ALL --security-opt no-new-privileges --restart no --stop-signal SIGINT --pids-limit 128 --memory 1g --cpus 1 --tmpfs /tmp:rw,nosuid,nodev,mode=1777,size=64m --mount "$mount" --entrypoint /bin/sh "$id" -ceu '
  initdb -D /var/lib/postgresql/data/pgdata -U supabase_admin -A trust --encoding=UTF8 --locale-provider=icu --icu-locale=en-US --locale=en_US.UTF-8
  exec postgres -D /var/lib/postgresql/data/pgdata -c listen_addresses= -c unix_socket_directories=/tmp -c port=5432 -c shared_preload_libraries=pg_cron,pg_net,pg_stat_statements -c cron.database_name=postgres -c cron.launch_active_jobs=off -c pg_net.database_name=postgres -c max_worker_processes=0 -c archive_mode=off
' >"$logdir/container-create.log" 2>&1
created=1
docker inspect "$name" | python3 -c 'import json,sys; x=json.load(sys.stdin)[0]; h=x["HostConfig"]; m=[v for v in x["Mounts"] if v["Type"]!="tmpfs"]; assert h["NetworkMode"]=="none" and h["ReadonlyRootfs"] and not h["Privileged"] and not h.get("PortBindings") and h["RestartPolicy"]["Name"]=="no" and "ALL" in h["CapDrop"] and x["Config"]["User"]=="postgres" and len(m)==1 and m[0]["Type"]=="volume" and m[0]["Name"]==sys.argv[1] and m[0]["Destination"]=="/var/lib/postgresql/data"' "$vol"
echo QA_RUNTIME_ISOLATION=PASS
phase=start
docker start "$name" >"$logdir/start.log" 2>&1
sql() { docker exec -i "$name" psql -X -qAt -F '|' -v ON_ERROR_STOP=1 -h /tmp -p 5432 -U supabase_admin -d postgres "$@"; }
sql_cmd() { docker exec "$name" psql -X -qAt -F '|' -v ON_ERROR_STOP=1 -h /tmp -p 5432 -U supabase_admin -d postgres "$@" </dev/null; }
ready=0
phase=readiness
for i in $(seq 1 60); do
  if sql_cmd -c 'SELECT 1' >"$logdir/ready.log" 2>&1 && grep -Fxq 1 "$logdir/ready.log"; then ready=1; break; fi
  [[ "$(docker inspect --format '{{.State.Running}}' "$name")" == true ]] || break
  sleep 2
done
[[ "$ready" == 1 ]]
phase=runtime_settings
[[ "$(sql_cmd -c "SELECT current_setting('listen_addresses') || '|' || current_setting('cron.launch_active_jobs') || '|' || current_setting('max_worker_processes')" 2>"$logdir/settings.err")" == '|off|0' ]]
echo QA_OFFLINE_SERVER=READY_CRON_DISABLED
phase=roles
sql --single-transaction -f - <"$roles" >"$logdir/roles.log" 2>&1
sql_cmd -c 'ALTER DATABASE postgres OWNER TO postgres' >"$logdir/db-owner.log" 2>&1
echo QA_ROLE_RESTORE=PASS
phase=schema
docker exec -i "$name" pg_restore --schema-only --exit-on-error --single-transaction --no-tablespaces -h /tmp -p 5432 -U supabase_admin -d postgres <"$archive" >"$logdir/restore.log" 2>&1
echo QA_SCHEMA_RESTORE=PASS
phase=catalog
for entry in readonly_stage2_structural_fingerprint_v01.sql readonly_p0_private_function_catalog_fingerprint_v01.sql; do
  { echo 'BEGIN READ ONLY;'; git show "$source_ref:ops/sql/$entry"; echo; echo 'COMMIT;'; } | sql >"$logdir/$entry.out" 2>"$logdir/$entry.err"
done
python3 - "$logdir" <<'PY'
from pathlib import Path
import sys
p=Path(sys.argv[1])
s=(p/'readonly_stage2_structural_fingerprint_v01.sql.out').read_text().splitlines()
f=(p/'readonly_p0_private_function_catalog_fingerprint_v01.sql.out').read_text().splitlines()
expected='128|128|3012|360|0|131|108|36|21|c802a3e3d96d620a20adc8c3af350472|5a7e8cbe8b8450677f6be84a77caaa6e|5c5b202307ef6bb57b4a9b08082c2a1e|c9785c793fa51a732c2edc96ba22c7eb'
ext={'http|1.6|extensions','pg_cron|1.6.4|pg_catalog','pg_net|0.20.4|extensions','pg_stat_statements|1.11|extensions','pgcrypto|1.3|extensions','plpgsql|1.0|pg_catalog','supabase_vault|0.3.1|vault','uuid-ossp|1.1|extensions'}
func={'private|110|65|110|8fae5afad12f3040d30d0416cbfd9be1','public|10|5|10|a75b1d2ed683766dbd5ffa3830f7f087','0|0|'}
assert s and len(s[0].split('|'))==13
fields=s[0].split('|')
assert all(x.isdigit() for x in fields[:9])
print('QA_APPLICATION_TABLES='+fields[0])
print('QA_APPLICATION_TRIGGERS='+fields[5])
print('QA_APPLICATION_INDEXES='+fields[3])
checks={'STRUCTURAL_FINGERPRINT':s[0]==expected,'EXTENSION_IDENTITIES':set(s[1:])==ext,'FUNCTION_CUSTODY':set(f)==func}
for k,v in checks.items(): print('QA_'+k+'='+('MATCH' if v else 'MISMATCH'))
print('QA_REFERENCE_CATALOG_MATCH='+('YES' if all(checks.values()) else 'NO_REVIEW_REQUIRED'))
sys.exit(0 if all(checks.values()) else 3)
PY
phase=completed
echo QA_LOGICAL_RESTORE_AND_SCOPED_CATALOG_CHECK=COMPLETE
# EXIT trap always stops the new server and verifies original/backup custody.

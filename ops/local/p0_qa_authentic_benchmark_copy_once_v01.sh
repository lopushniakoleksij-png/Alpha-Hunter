#!/usr/bin/env bash
# Offline preparation of separate benchmark storage; never starts PostgreSQL.
set -Eeuo pipefail
set +x
umask 077
[[ $# == 1 && "$1" == --approve-benchmark-copy ]]
[[ "${CODESPACES:-}" == true && "${GITHUB_ACTIONS:-}" != true && "$(git branch --show-current)" == fix/supabase-write-timeout-qa ]]
exec </dev/null
root="$HOME/.alpha-hunter-private-dbqa"
[[ -d "$root" && ! -L "$root" && "$(stat -c %a "$root")" == 700 ]]
source=ah-p0-logical-restore-data-20261128-v03
target=ah-p0-authentic-benchmark-data-20261128-v01
old=ah-p0-logical-restore-20261128-v03
image=public.ecr.aws/supabase/postgres:17.6.1.156
for c in alpha-hunter-private-postgres17-qa ah-p0-third-catalog-port-corrected-once ah-p0-logical-restore-20261128-v01 ah-p0-logical-restore-20261128-v02 "$old" ah-p0-acl-census-20261128-v01 ah-p0-acl-component-census-20261128-v01; do
  [[ "$(docker inspect --format '{{.State.Status}}' "$c")" == exited ]]
done
[[ -z "$(docker ps -q --filter volume="$source")" ]]
docker volume inspect "$source" >/dev/null
if docker volume inspect "$target" >/dev/null 2>&1; then echo QA_BENCHMARK_COPY=ALREADY_EXISTS_DO_NOT_RETRY; exit 2; fi
id=$(docker image inspect --format '{{.Id}}' "$image")
[[ "$id" == "$(docker inspect --format '{{.Image}}' "$old")" ]]
docker inspect "$old" | python3 -c 'import json,sys; x=json.load(sys.stdin)[0]; m=[a for a in x["Mounts"] if a["Type"]!="tmpfs"]; assert x["State"]["ExitCode"]==0 and len(m)==1 and m[0]["Type"]=="volume" and m[0]["Name"]==sys.argv[1] and m[0]["Destination"]=="/var/lib/postgresql/data"' "$source"
logs=$(mktemp -d "$root/p0_benchmark_copy_XXXXXXXX")
phase=preflight
trap 'rc=$?; if [[ $rc != 0 ]]; then echo "QA_BENCHMARK_COPY=BLOCKED_PHASE_$phase"; fi; echo QA_PRODUCTION_CONNECTION=NONE; echo QA_BENCHMARKS=NOT_PERFORMED; echo QA_RELEASE=NO_GO' EXIT
# Source must be clean, with no external tablespaces or symlinks. Check space.
docker run --rm --pull=never --network none --read-only --user 0:0 --cap-drop ALL --cap-add DAC_OVERRIDE --security-opt no-new-privileges --mount "type=volume,source=$source,target=/var/lib/postgresql/data,readonly,volume-nocopy" --entrypoint /bin/sh "$id" -ceu '
 d=/var/lib/postgresql/data
 test "$(cat "$d/pgdata/PG_VERSION")" = 17
 test ! -e "$d/pgdata/postmaster.pid"
 test -z "$(find "$d" -type l -print -quit)"
 test -z "$(find "$d/pgdata/pg_tblspc" -mindepth 1 -print -quit)"
 LC_ALL=C pg_controldata "$d/pgdata" | grep -Eq "^Database cluster state:[[:space:]]+shut down$"
 size=$(du -sk "$d" | cut -f1)
 free=$(df -Pk "$d" | awk "NR==2 {print \$4}")
 test "$free" -ge "$((size*2+2097152))"
' >"$logs/preflight.log" 2>&1
echo QA_SOURCE_CLEAN_OFFLINE=PASS
phase=copy
docker volume create "$target" >"$logs/volume.log" 2>&1
docker run --rm --pull=never --network none --read-only --user 0:0 --cap-drop ALL --cap-add DAC_OVERRIDE --cap-add CHOWN --cap-add FOWNER --security-opt no-new-privileges --mount "type=volume,source=$source,target=/var/lib/postgresql/data,readonly,volume-nocopy" --mount "type=volume,source=$target,target=/qa-copy,volume-nocopy" --entrypoint /bin/bash "$id" -Eeuo pipefail -c '
 src=/var/lib/postgresql/data
 dst=/qa-copy
 test -z "$(find "$dst" -mindepth 1 -print -quit)"
 hash_files() { (cd "$1"; find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum | sha256sum | cut -d" " -f1); }
 hash_meta() { (cd "$1"; find . -mindepth 1 -printf "%p|%y|%m|%U|%G\n" | LC_ALL=C sort | sha256sum | cut -d" " -f1); }
 before=$(hash_files "$src")
 meta=$(hash_meta "$src")
 cp -a "$src/." "$dst/"
 test "$before" = "$(hash_files "$dst")"
 test "$before" = "$(hash_files "$src")"
 test "$meta" = "$(hash_meta "$dst")"
 test "$meta" = "$(hash_meta "$src")"
 test ! -e "$dst/pgdata/postmaster.pid"
 LC_ALL=C pg_controldata "$dst/pgdata" | grep -Eq "^Database cluster state:[[:space:]]+shut down$"
' >"$logs/copy.log" 2>&1
echo QA_BENCHMARK_COPY=CHECKSUM_AND_METADATA_MATCH
echo QA_DATABASE_SERVER_STARTED=NO
phase=fixture_inventory
python3 - "$root" <<'PY'
from pathlib import Path
import json,sys
d=Path(sys.argv[1])/'bench-fixtures'
for n in (30,50,61):
    f=d/f'{n}.json'
    if not f.is_file() or f.is_symlink() or f.stat().st_mode & 0o777 != 0o600:
        print(f'QA_FIXTURE_{n}=MISSING_OR_UNSAFE')
        continue
    try:
        x=json.loads(f.read_text())
        keys=('p_parent','p_children','p_signals','p_features','p_readiness')
        valid=x.get('synthetic_only') is True and all(isinstance(x.get(k),list) for k in keys) and len(x['p_parent'])==1 and len(x['p_children'])==n
        print(f'QA_FIXTURE_{n}='+('PRESENT_PRELIMINARY' if valid else 'REVIEW_REQUIRED'))
    except (ValueError,TypeError,OSError,AttributeError):
        print(f'QA_FIXTURE_{n}=REVIEW_REQUIRED')
PY
echo QA_BENCHMARK_PREPARATION=COMPLETE

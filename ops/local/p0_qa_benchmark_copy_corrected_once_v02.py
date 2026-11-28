#!/usr/bin/env python3
"""One-shot offline copy to new benchmark storage, then independent tar verification."""
import hashlib
import os
from pathlib import PurePosixPath
import subprocess as sp
import tarfile
import sys
import json
from pathlib import Path

SOURCE = "ah-p0-logical-restore-data-20261128-v03"
PREVIOUS = "ah-p0-authentic-benchmark-data-20261128-v01"
TARGET = "ah-p0-authentic-benchmark-data-20261128-v02"
IMAGE = "public.ecr.aws/supabase/postgres:17.6.1.156"

def require(ok, label):
    if not ok:
        raise RuntimeError(label)

def command(args):
    p = sp.run(args, capture_output=True, check=False)
    require(p.returncode == 0, "DOCKER_OR_GIT_CHECK_FAILED")
    return p.stdout.strip()

def inspect(volume, image_id):
    command(["docker","volume","inspect",volume])
    require(not command(["docker","ps","-q","--filter","volume="+volume]), "VOLUME_IN_USE")
    cmd = ["docker","run","--rm","--pull=never","--network","none",
           "--read-only","--user","0:0","--cap-drop","ALL",
           "--cap-add","DAC_OVERRIDE","--security-opt","no-new-privileges",
           "--mount",f"type=volume,source={volume},target=/var/lib/postgresql/data,readonly,volume-nocopy",
           "--entrypoint","/bin/sh",image_id,
           "-c","exec tar -cf - -C /var/lib/postgresql/data ."]
    files, metadata = {}, {}
    with sp.Popen(cmd, stdout=sp.PIPE, stderr=sp.DEVNULL) as p:
        try:
            with tarfile.open(fileobj=p.stdout,mode="r|*") as t:
                for m in t:
                    path=PurePosixPath(m.name)
                    require(not path.is_absolute() and ".." not in path.parts,"UNSAFE_PATH")
                    if str(path)==".":
                        continue
                    name=str(path)
                    require(name not in metadata,"DUPLICATE_ENTRY")
                    require(m.isfile() or m.isdir(),"UNSUPPORTED_ENTRY")
                    metadata[name]=(m.type,m.mode,m.uid,m.gid)
                    if m.isfile():
                        h=hashlib.sha256()
                        f=t.extractfile(m)
                        require(f is not None,"UNREADABLE_FILE")
                        for block in iter(lambda:f.read(1048576),b""):
                            h.update(block)
                        files[name]=h.hexdigest()
            while p.stdout.read(1048576):
                pass
            require(p.wait()==0,"ARCHIVE_READ_FAILED")
        finally:
            if p.poll() is None:
                p.kill()
                p.wait()
    require(not command(["docker","ps","-q","--filter","volume="+volume]),"VOLUME_IN_USE")
    return files, metadata

def markers(files):
    return ("pgdata/PG_VERSION" in files
            and "pgdata/global/pg_control" in files
            and "pgdata/postmaster.pid" not in files)

def stopped():
    for c in ("alpha-hunter-private-postgres17-qa",
              "ah-p0-third-catalog-port-corrected-once",
              "ah-p0-logical-restore-20261128-v01",
              "ah-p0-logical-restore-20261128-v02",
              "ah-p0-logical-restore-20261128-v03",
              "ah-p0-acl-census-20261128-v01",
              "ah-p0-acl-component-census-20261128-v01"):
        require(command(["docker","inspect","--format","{{.State.Status}}",c])==b"exited","PROTECTED_CONTAINER_NOT_STOPPED")
    for v in (SOURCE,PREVIOUS,TARGET):
        require(not command(["docker","ps","-q","--filter","volume="+v]),"VOLUME_IN_USE")

def main():
    require(sys.argv[1:]==["--approve-corrected-benchmark-copy"],"APPROVAL_REQUIRED")
    require(os.environ.get("CODESPACES")=="true" and os.environ.get("GITHUB_ACTIONS")!="true","WRONG_ENVIRONMENT")
    require(command(["git","branch","--show-current"])==b"fix/supabase-write-timeout-qa","WRONG_BRANCH")
    image_id=command(["docker","image","inspect","--format","{{.Id}}",IMAGE]).decode()
    require(image_id.startswith("sha256:"),"IMAGE_ID_INVALID")
    require(command(["docker","inspect","--format","{{.Image}}","ah-p0-logical-restore-20261128-v03"]).decode()==image_id,"SOURCE_IMAGE_MISMATCH")
    stopped()
    existing=command(["docker","volume","ls","--format","{{.Name}}"]).decode().splitlines()
    require(TARGET not in existing,"TARGET_ALREADY_EXISTS_NO_RETRY")
    a,am=inspect(SOURCE,image_id)
    old,oldm=inspect(PREVIOUS,image_id)
    require(len(a)==2181 and markers(a),"SOURCE_FILE_INVENTORY_CHANGED")
    require(not old,"PREVIOUS_TARGET_NOT_EMPTY")
    print("QA_SOURCE_FILES="+str(len(a)),flush=True)
    print("QA_PREVIOUS_TARGET_PRESERVED=YES",flush=True)
    base=["docker","run","--rm","--pull=never","--network","none",
          "--read-only","--user","0:0","--cap-drop","ALL",
          "--cap-add","DAC_OVERRIDE","--security-opt","no-new-privileges"]
    srcmount=["--mount",f"type=volume,source={SOURCE},target=/var/lib/postgresql/data,readonly,volume-nocopy"]
    pre=base+srcmount+["--entrypoint","/bin/sh",image_id,"-ceu",'''
d=/var/lib/postgresql/data
test "$(cat "$d/pgdata/PG_VERSION")" = 17
test ! -e "$d/pgdata/postmaster.pid"
control=$(LC_ALL=C pg_controldata "$d/pgdata")
printf '%s\n' "$control" | grep -Eq '^Database cluster state:[[:space:]]+shut down$'
size=$(du -sk "$d" | cut -f1)
free=$(df -Pk "$d" | awk 'NR==2 {print $4}')
test "$free" -ge "$((size*2+2097152))"
''']
    command(pre)
    print("QA_SOURCE_CLEAN_AND_DISK_HEADROOM=PASS",flush=True)
    stopped()
    command(["docker","volume","create",TARGET])
    # No GNU-specific find flags. Source mount is always read-only.
    cp=base+["--cap-add","CHOWN","--cap-add","FOWNER","--cap-add","FSETID"]+srcmount+[
        "--mount",f"type=volume,source={TARGET},target=/qa-copy,volume-nocopy",
        "--entrypoint","/bin/sh",image_id,"-ceu",'''
test -z "$(ls -A /qa-copy)"
cp -a /var/lib/postgresql/data/. /qa-copy/
''']
    p=sp.run(cp,capture_output=True,check=False)
    if p.returncode:
        print("QA_COPY_EXIT="+str(p.returncode))
        for label,needle in (("PERMISSION","permission denied"),("OPERATION","operation not permitted"),("SPACE","no space left"),("READONLY","read-only file system"),("OPTION","unrecognized option")):
            print("QA_COPY_"+label+"="+("YES" if needle in p.stderr.decode(errors="replace").lower() else "NO"))
        require(False,"COPY_COMMAND_FAILED")
    b,bm=inspect(TARGET,image_id)
    a2,am2=inspect(SOURCE,image_id)
    old2,oldm2=inspect(PREVIOUS,image_id)
    stopped()
    require(a==a2 and am==am2 and old==old2 and oldm==oldm2,"PROTECTED_VOLUME_CHANGED")
    print("QA_TARGET_FILES="+str(len(b)))
    print("QA_FILE_CHECKSUMS="+("MATCH" if a==b else "MISMATCH"))
    print("QA_FILE_METADATA="+("MATCH" if am==bm else "MISMATCH"))
    require(a==b and am==bm and markers(b),"COPY_VERIFICATION_FAILED")
    print("QA_COPY_VERIFIED=YES",flush=True)
    print("QA_PROTECTED_VOLUMES_UNCHANGED=YES")
    for n in (30,50,61):
        f=Path.home()/".alpha-hunter-private-dbqa"/"bench-fixtures"/f"{n}.json"
        state="MISSING_OR_UNSAFE"
        if f.is_file() and not f.is_symlink() and f.stat().st_mode & 0o777 == 0o600:
            try:
                x=json.loads(f.read_text())
                keys=("p_parent","p_children","p_signals","p_features","p_readiness")
                ok=x.get("synthetic_only") is True and all(isinstance(x.get(k),list) for k in keys) and len(x["p_parent"])==1 and len(x["p_children"])==n
                state="PRESENT_PRELIMINARY" if ok else "REVIEW_REQUIRED"
            except (ValueError,TypeError,OSError,AttributeError):
                state="REVIEW_REQUIRED"
        print(f"QA_FIXTURE_{n}={state}")
    return 0

if __name__=="__main__":
    try:
        rc=main()
    except Exception as e:
        print("QA_COPY_BLOCKED="+(str(e) if isinstance(e,RuntimeError) else type(e).__name__))
        rc=3
    print("QA_DATABASE_RESTART=NO")
    print("QA_BENCHMARKS=NOT_PERFORMED")
    print("QA_RELEASE=NO_GO")
    sys.exit(rc)

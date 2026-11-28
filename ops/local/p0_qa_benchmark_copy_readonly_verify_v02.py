#!/usr/bin/env python3
"""Read-only volume comparison. No database start, copy, deletion or repair."""
import hashlib
import os
from pathlib import PurePosixPath
import subprocess as sp
import tarfile
import sys

SOURCE = "ah-p0-logical-restore-data-20261128-v03"
TARGET = "ah-p0-authentic-benchmark-data-20261128-v01"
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

def main():
    require(os.environ.get("CODESPACES")=="true" and os.environ.get("GITHUB_ACTIONS")!="true","WRONG_ENVIRONMENT")
    require(command(["git","branch","--show-current"])==b"fix/supabase-write-timeout-qa","WRONG_BRANCH")
    image_id=command(["docker","image","inspect","--format","{{.Id}}",IMAGE]).decode()
    require(image_id.startswith("sha256:"),"IMAGE_ID_INVALID")
    for c in ("alpha-hunter-private-postgres17-qa","ah-p0-logical-restore-20261128-v03"):
        require(command(["docker","inspect","--format","{{.State.Status}}",c])==b"exited","SOURCE_NOT_STOPPED")
    a,am=inspect(SOURCE,image_id)
    b,bm=inspect(TARGET,image_id)
    print("SOURCE_FILES="+str(len(a)))
    print("TARGET_FILES="+str(len(b)))
    print("SOURCE_PG_MARKERS="+("PASS" if markers(a) else "FAIL"))
    print("TARGET_PG_MARKERS="+("PASS" if markers(b) else "FAIL"))
    print("QA_FILE_CHECKSUMS="+("MATCH" if a and a==b else "MISMATCH"))
    print("QA_FILE_METADATA="+("MATCH" if am and am==bm else "MISMATCH"))
    ok=bool(a and b and markers(a) and markers(b) and a==b and am==bm)
    print("QA_COPY_VERIFIED="+("YES" if ok else "NO"))
    return 0 if ok else 2

if __name__=="__main__":
    try:
        rc=main()
    except Exception as e:
        print("QA_VERIFIER_BLOCKED="+type(e).__name__)
        rc=3
    print("QA_DATABASE_RESTART=NO")
    print("QA_RELEASE=NO_GO")
    sys.exit(rc)

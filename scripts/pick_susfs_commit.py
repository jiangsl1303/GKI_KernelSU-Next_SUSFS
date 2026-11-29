#!/usr/bin/env python3
"""Pick the newest KernelSU-Next commit whose built-in SUSFS compiles against
*this* kernel tree.

Why this exists (same disease as the OnePlus vendor tree, different symptom)
---------------------------------------------------------------------------
The GKI repo takes SUSFS from KernelSU-Next's `dev` branch, not from
simonpunk/susfs4ksu. So "latest SUSFS patch" means "latest `dev` commit" -- but
`dev` moves several times a week (448405a1 on 2026-11-28 alone), and its
`kernel/susfs/` code tracks whatever GKI sublevel the maintainer happens to run.
When it jumps ahead of the tree we build, the LKM fails to compile and the
whole job used to die with it.

The OnePlus repo solved the same class of problem with susfs_pick_commit.py:
walk candidates newest first, keep the first that actually applies. Here the
"applies" test is a **compile** test, not a `patch --dry-run`, because there is
no patch to apply -- the sources are in-tree.

What it does
------------
1. Resolve the target ref (default: `dev`) to a SHA list, newest first.
2. For each candidate, `git archive` just `kernel/` out of the KSN repo at that
   SHA into a scratch dir (shallow, blobless fetch: cheap even at 10 commits).
3. Point the kernel tree's `drivers/kernelsu` symlink at the candidate and run
   `make -C $OUT M=<candidate>/kernel/susfs modules` with the same flags the
   real build uses.
4. First candidate that produces susfs_guard_lkm.ko wins. On success the
   candidate is checked out in `$KSU_DIR` so the rest of the build (and the
   artifact metadata) sees exactly the pinned commit.

Uses the already-compiled out/ tree, so each probe costs one compile of ~130
LKM objects, not a kernel rebuild.

Usage (called by scripts/kernelsu.sh, also runnable by hand):
  python3 scripts/pick_susfs_commit.py \
      --ksu-dir  $WORKSPACE/android-kernel/KernelSU-Next \
      --kernel-dir $WORKSPACE/android-kernel \
      --out      $WORKSPACE/android-kernel/out \
      --target-ref dev --max-tries 6 --out-json /tmp/pick.json

Exit codes: 0 = pinned (or the first candidate was already fine),
            1 = no candidate compiled (caller decides what to do),
            2 = infrastructure problem (no network, no out/ tree...).
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

KSN = "https://github.com/KernelSU-Next/KernelSU-Next"
VERSION_HEADERS = (
    "kernel/susfs/susfs_core.h",
    "kernel/susfs/susfs_abi.h",
    "kernel/susfs/susfs.h",
)


def log(msg: str) -> None:
    print(msg, flush=True)


def run(cmd: list[str], cwd: Path | None = None, timeout: int | None = None,
        quiet: bool = False) -> subprocess.CompletedProcess:
    return subprocess.run(
        cmd, cwd=cwd, timeout=timeout, text=True,
        stdout=subprocess.DEVNULL if quiet else subprocess.PIPE,
        stderr=subprocess.STDOUT if not quiet else subprocess.DEVNULL,
        check=False,
    )


def git(*args: str, cwd: Path | None = None, quiet: bool = False) -> subprocess.CompletedProcess:
    return run(["git", *args], cwd=cwd, quiet=quiet)


def resolve_candidates(ksu_dir: Path, target_ref: str, limit: int) -> list[str]:
    """SHAs of target_ref newest-first, following the branch's own history."""
    if not (ksu_dir / ".git").exists():
        raise RuntimeError(f"{ksu_dir} is not a git checkout")
    # Make sure the ref is present (setup.sh does a full clone, so usually is).
    if git("-C", str(ksu_dir), "rev-parse", "--verify", "--quiet",
           f"{target_ref}^{{commit}}", quiet=True).returncode != 0:
        log(f"[!] {target_ref} not local, fetching")
        git("-C", str(ksu_dir), "fetch", "-q", "--depth=1", "origin", target_ref)
    p = run(["git", "-C", str(ksu_dir), "rev-list", f"--max-count={limit}",
             f"{target_ref}"])
    if p.returncode != 0:
        raise RuntimeError(f"rev-list failed: {p.stdout}")
    return [s for s in p.stdout.split() if s]


def version_of(ksu_dir: Path, sha: str) -> dict[str, str]:
    """SUSFS versions at a commit, read from the three headers it has lived in."""
    out: dict[str, str] = {}
    for rel in VERSION_HEADERS:
        p = run(["git", "-C", str(ksu_dir), "show", f"{sha}:{rel}"])
        if p.returncode != 0:
            continue
        for line in p.stdout.splitlines():
            line = line.strip()
            if line.startswith("#define SUSFS_LKM_VERSION") and "lkm" not in out:
                out["lkm"] = line.split('"')[1] if '"' in line else ""
            elif line.startswith("#define SUSFS_VERSION_STR") and "abi" not in out:
                out["abi"] = line.split('"')[1] if '"' in line else ""
    return out


def link_module(candidate_src: Path, kernel_dir: Path):
    """Point drivers/kernelsu at the candidate.

    Returns the renamed original link (or None) so unlink_module() can put it
    back exactly as it was.
    """
    link = kernel_dir / "drivers" / "kernelsu"
    link.parent.mkdir(parents=True, exist_ok=True)
    backup = None
    if link.is_symlink() or link.exists():
        backup = link.with_name("kernelsu.preprobe")
        if backup.exists() or backup.is_symlink():
            backup.unlink()
        shutil.move(str(link), str(backup))
    os.symlink(os.path.relpath(candidate_src / "kernel", kernel_dir / "drivers"), link)
    return backup


def unlink_module(kernel_dir: Path, backup) -> None:
    link = kernel_dir / "drivers" / "kernelsu"
    if link.is_symlink() or link.exists():
        link.unlink()
    if backup is not None and backup.exists():
        shutil.move(str(backup), str(link))


def probe(candidate_src: Path, kernel_dir: Path, out: Path, cc: str,
          hostcflags: str, extra_cflags: str, prepare: bool = True) -> bool:
    """Compile kernel/susfs against the out/ tree. True on success.

    `extra_cflags` must be what the real LKM build passes (see
    susfs_extra_cflags() in scripts/susfs.sh) -- otherwise the probe validates
    a different command line than the one that will actually run.
    """
    mod = candidate_src / "kernel" / "susfs"
    if not mod.is_dir():
        log(f"    no kernel/susfs in this commit, skipping")
        return False
    # The build normally reaches the module through drivers/kernelsu (a
    # symlink into the KSN checkout). Repoint it so anything the module pulls
    # in by relative path resolves inside the candidate.
    backup = link_module(candidate_src, kernel_dir)
    try:
        clang = Path(cc)
        if not clang.exists():
            log(f"    compiler not found: {cc}")
            return False
        if prepare:
            # A fresh out/ (or one whose modules_prepare ran against the other
            # KSN tree) has no Module.symvers for an external module build; the
            # probe would then fail for a reason that has nothing to do with
            # the candidate. Cheap and idempotent when it is already prepared.
            log("    probe: make modules_prepare")
            run(["make", "-j%d" % (os.cpu_count() or 4), f"O={out}", "ARCH=arm64",
                 f"CC={cc}", "LLVM=1", "LLVM_IAS=1", f"HOSTCFLAGS={hostcflags}",
                 "modules_prepare"], cwd=kernel_dir, quiet=False)

        ko = mod / "susfs_guard_lkm.ko"
        if ko.exists():
            ko.unlink()
        cmd = [
            "make", "-j%d" % (os.cpu_count() or 4), "-C", str(out),
            f"M={mod}", "ARCH=arm64",
            f"CC={cc}", "LLVM=1", "LLVM_IAS=1", "KBUILD_MODPOST_WARN=1",
            f"HOSTCFLAGS={hostcflags}", f"KCFLAGS={extra_cflags}",
            "modules",
        ]
        log(f"    probe: make -C out M={mod} modules")
        p = run(cmd, cwd=kernel_dir, quiet=False)
        ok = ko.exists()
        if not ok and p.stdout:
            # Keep the interesting lines only: a full build log is 10k lines.
            lines = [l for l in p.stdout.splitlines()
                     if "error" in l.lower() or "Error " in l]
            for l in lines[:12]:
                log(f"      {l}")
        return ok
    finally:
        unlink_module(kernel_dir, backup)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--ksu-dir", required=True, help="KernelSU-Next checkout")
    ap.add_argument("--kernel-dir", required=True)
    ap.add_argument("--out", required=True, help="kernel out/ tree (already built)")
    ap.add_argument("--target-ref", default="dev")
    ap.add_argument("--max-tries", type=int, default=6)
    ap.add_argument("--cc", default="")
    ap.add_argument("--hostcflags", default="-Wno-error")
    ap.add_argument("--extra-cflags", default="")
    ap.add_argument("--out-json", default="")
    ap.add_argument("--scratch", default="")
    a = ap.parse_args()

    ksu_dir = Path(a.ksu_dir).resolve()
    kernel_dir = Path(a.kernel_dir).resolve()
    out = Path(a.out).resolve()

    if not (out / ".config").exists():
        log(f"[x] {out}/.config missing; the kernel must be built before probing")
        return 2

    try:
        shas = resolve_candidates(ksu_dir, a.target_ref, a.max_tries)
    except Exception as exc:  # noqa: BLE001
        log(f"[x] cannot list candidates: {exc}")
        return 2
    if not shas:
        log(f"[x] no commits on {a.target_ref}")
        return 2

    log(f"[*] {len(shas)} candidate(s) on {a.target_ref}, newest first")
    scratch = Path(a.scratch or tempfile.mkdtemp(prefix="ksu-pick-"))
    scratch.mkdir(parents=True, exist_ok=True)

    picked: dict[str, str] | None = None
    for i, sha in enumerate(shas, 1):
        ver = version_of(ksu_dir, sha)
        short = sha[:10]
        log(f"[{i}/{len(shas)}] {short} SUSFS abi={ver.get('abi','?')} lkm={ver.get('lkm','?')}")
        src = scratch / short
        if src.exists():
            shutil.rmtree(src)
        src.mkdir(parents=True)
        try:
            # `git archive` needs the objects locally; a blobless fetch of one
            # commit is ~a few MB, far cheaper than cloning dev.
            if git("-C", str(ksu_dir), "cat-file", "-e", f"{sha}^{{commit}}",
                   quiet=True).returncode != 0:
                git("-C", str(ksu_dir), "fetch", "-q", "--depth=1", "origin", sha)
            tar = scratch / f"{short}.tar"
            p = run(["git", "-C", str(ksu_dir), "archive", "--format=tar",
                     f"--output={tar}", sha, "kernel"])
            if p.returncode != 0:
                log(f"    archive failed: {p.stdout[:300]}")
                continue
            run(["tar", "-xf", str(tar), "-C", str(src)])
            tar.unlink(missing_ok=True)

            cc = a.cc or shutil.which("clang") or "clang"
            if probe(src, kernel_dir, out, cc, a.hostcflags, a.extra_cflags):
                picked = {"sha": sha, "src": str(src), **ver}
                log(f"[+] {short} compiles cleanly")
                break
            log(f"[-] {short} does not compile, trying older")
        except Exception as exc:  # noqa: BLE001
            # One candidate blowing up (missing files, ENOSPC in scratch, a
            # symlink that cannot be created) must read as "this candidate did
            # not work", not as a traceback that skips the whole fallback.
            log(f"[!] {short}: {type(exc).__name__}: {exc}")
        finally:
            if picked is None or picked.get("sha") != sha:
                shutil.rmtree(src, ignore_errors=True)

    if picked is None:
        log("[x] none of the candidates compiled against this tree")
        if a.out_json:
            Path(a.out_json).write_text(json.dumps({"picked": None}, indent=2))
        return 1

    # Move the checkout onto the winner so the real build and the metadata
    # (KSU_COMMIT, version labels) agree with what was probed.
    if git("-C", str(ksu_dir), "cat-file", "-e",
           f"{picked['sha']}^{{commit}}", quiet=True).returncode != 0:
        git("-C", str(ksu_dir), "fetch", "-q", "--depth=1", "origin", picked["sha"])
    p = git("-C", str(ksu_dir), "checkout", "-q", "--detach", picked["sha"])
    if p.returncode != 0:
        log(f"[x] could not check out {picked['sha']}: {p.stdout}")
        return 2

    log(f"PICKED {picked['sha']} {picked.get('abi','')} {picked.get('lkm','')}")
    if a.out_json:
        Path(a.out_json).write_text(json.dumps(picked, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
"""Deterministic branch weaver and rebase manager for coreboot branches."""

from __future__ import annotations

import argparse
import fnmatch
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import tomllib
from collections.abc import Mapping, Sequence
from dataclasses import dataclass
from pathlib import Path

DENYLISTED_EXACT: tuple[str, ...] = ("tom", "master", "main")
DENYLISTED_PREFIXES: tuple[str, ...] = ("apu2-", "cwwk-", "cyan-")

FORBIDDEN_UPSTREAM_PATHS: tuple[str, ...] = (
    ".github/",
    "loom/",
    "nix/",
    "patches/",
    "flake.nix",
    "flake.lock",
    "shell.nix",
    "redrix-vboot.fmd",
    "redrix.fmd",
    "test-qemu-q35.nix",
    "test-qemu-q35-tpm2.nix",
    "README.md",
    "NORTHSTAR.md",
    "PLAN.md",
)

SENSITIVE_BASENAME_PATTERNS: tuple[str, ...] = (
    "*.rom",
    "*.vbprivk",
    "*.vbpubk",
    "*.keyblock",
    "ro_vpd*",
    "si_desc*",
    "si_me*",
)

LOCAL_CI_EXTRA_SENSITIVE_PATTERNS: tuple[str, ...] = (
    "*.bin",
    "*.vbt",
)

# Validator and test files contain the leak-detection patterns themselves.
LOCAL_CI_CONTENT_SKIP_PATHS: frozenset[str] = frozenset(
    {
        "loom/weave.py",
        "loom/weave.sh",
        "loom/test-weave.sh",
        "loom/verify-rom.py",
    }
)

LOCAL_CI_FORBIDDEN_LINE_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("dsm_calib_ speaker calibration data", re.compile(r"dsm_calib_")),
    ("hardcoded /home/dev/ path", re.compile(r"/home/dev/")),
    ("private key header", re.compile(r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----")),
    (
        "non-devkey vboot signing path",
        re.compile(
            r'(?:CONFIG_)?VBOOT_(?:ROOT_KEY|FIRMWARE_PRIVKEY|KEYBLOCK|RECOVERY_KEY|KERNEL_KEY)\s*=\s*"(?!\$\(VBOOT_SOURCE\)/tests/devkeys/)'
        ),
    ),
)


@dataclass(frozen=True)
class BranchSpec:
    name: str
    stacked_on: str | None = None
    upstream: bool = True
    rebase: bool = True


@dataclass(frozen=True)
class Manifest:
    base: str
    integration_branch: str
    mirror_branch: str
    upstream_url: str
    branches: tuple[BranchSpec, ...]


def assert_branch_allowed(name: str) -> None:
    if name in DENYLISTED_EXACT or any(name.startswith(p) for p in DENYLISTED_PREFIXES):
        raise RuntimeError(
            f"Refusing to operate on denylisted branch '{name}' "
            f"(protected legacy prefixes: {', '.join(DENYLISTED_PREFIXES)} "
            f"and exact names: {', '.join(DENYLISTED_EXACT)})"
        )


def run(
    cmd: Sequence[str],
    cwd: Path,
    *,
    check: bool = True,
    capture: bool = True,
) -> str:
    res = subprocess.run(
        cmd,
        cwd=cwd,
        text=True,
        stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.PIPE if capture else None,
    )
    if check and res.returncode != 0:
        msg = f"Command failed ({res.returncode}): {' '.join(cmd)}"
        if capture:
            if res.stdout:
                msg += f"\n--- stdout ---\n{res.stdout.strip()}"
            if res.stderr:
                msg += f"\n--- stderr ---\n{res.stderr.strip()}"
        raise RuntimeError(msg)
    return res.stdout.strip() if capture and res.stdout else ""


def ref_exists(repo: Path, ref: str) -> bool:
    res = subprocess.run(
        ["git", "rev-parse", "--verify", "--quiet", f"{ref}^{{commit}}"],
        cwd=repo,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    return res.returncode == 0


def ensure_local_branch(repo: Path, name: str, remote: str = "origin") -> None:
    if ref_exists(repo, f"refs/heads/{name}"):
        return
    if ref_exists(repo, f"refs/remotes/{remote}/{name}"):
        run(["git", "branch", "--track", name, f"{remote}/{name}"], cwd=repo)
        return
    if ref_exists(repo, name):
        return
    raise RuntimeError(
        f"Required ref or branch '{name}' does not exist locally or on '{remote}'"
    )


def load_manifest(path: Path) -> Manifest:
    with path.open("rb") as f:
        data = tomllib.load(f)
    base = data.get("base")
    raw_branches = data.get("branch", [])
    if not isinstance(base, str) or not base or not isinstance(raw_branches, list) or not raw_branches:
        raise RuntimeError(f"Invalid manifest {path}: missing 'base' or '[[branch]]' entries")

    integration = str(data.get("integration_branch", "lab/integration"))
    mirror = str(data.get("mirror_branch", ""))
    upstream_url = str(data.get("upstream_url", "https://review.coreboot.org/coreboot"))
    assert_branch_allowed(integration)
    if mirror:
        assert_branch_allowed(mirror)

    branches: list[BranchSpec] = []
    seen: set[str] = set()
    for raw in raw_branches:
        if not isinstance(raw, dict):
            raise RuntimeError(f"Invalid branch entry in {path}: {raw!r}")
        name = raw.get("name")
        if not isinstance(name, str) or not name:
            raise RuntimeError(f"Manifest entry missing 'name': {raw!r}")
        assert_branch_allowed(name)
        if name in seen:
            raise RuntimeError(f"Duplicate branch '{name}' in {path}")
        seen.add(name)
        stacked_on = raw.get("stacked_on")
        if stacked_on is not None and not isinstance(stacked_on, str):
            raise RuntimeError(f"Invalid stacked_on for branch '{name}': {stacked_on!r}")
        upstream = bool(raw.get("upstream", True))
        # local-ci carries .github/workflows/*; rebasing it would rewrite those commits
        # and block GITHUB_TOKEN pushes in scheduled rebase runs.
        rebase = bool(raw.get("rebase", name != "local-ci"))
        branches.append(
            BranchSpec(
                name=name,
                stacked_on=stacked_on,
                upstream=upstream,
                rebase=rebase,
            )
        )

    for b in branches:
        if b.stacked_on and b.stacked_on not in seen:
            raise RuntimeError(
                f"Branch '{b.name}' is stacked_on unknown branch '{b.stacked_on}'"
            )

    return Manifest(
        base=base,
        integration_branch=integration,
        mirror_branch=mirror,
        upstream_url=upstream_url,
        branches=tuple(branches),
    )


def topo_sort_branches(branches: Sequence[BranchSpec]) -> list[BranchSpec]:
    by_name = {b.name: b for b in branches}
    visited: dict[str, int] = {}
    ordered: list[BranchSpec] = []

    def visit(name: str) -> None:
        state = visited.get(name, 0)
        if state == 1:
            raise RuntimeError(f"Cycle detected in stacked_on chain involving '{name}'")
        if state == 2:
            return
        visited[name] = 1
        parent = by_name[name].stacked_on
        if parent:
            visit(parent)
        visited[name] = 2
        ordered.append(by_name[name])

    for b in branches:
        visit(b.name)
    return ordered


def leaf_branches(branches: Sequence[BranchSpec]) -> list[BranchSpec]:
    parents = {b.stacked_on for b in branches if b.stacked_on}
    return [b for b in branches if b.name not in parents]


def is_sensitive_path(path: str, extra_patterns: Sequence[str] = ()) -> bool:
    parts = path.split("/")
    if any(p.lower() == "blobs" for p in parts[:-1]):
        return True
    base = parts[-1].lower()
    return any(
        fnmatch.fnmatch(base, pat)
        for pat in (*SENSITIVE_BASENAME_PATTERNS, *extra_patterns)
    )


def verify_flake_lock(repo: Path, branch: str, lock_path: str) -> None:
    res = subprocess.run(
        ["git", "show", f"{branch}:{lock_path}"],
        cwd=repo,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    if res.returncode != 0:
        return
    data = json.loads(res.stdout)
    nodes = data.get("nodes", {})
    if not isinstance(nodes, dict):
        return
    for node_name, node in nodes.items():
        if not isinstance(node, dict):
            continue
        for section in ("locked", "original"):
            info = node.get(section)
            if not isinstance(info, dict):
                continue
            node_type = info.get("type", "")
            if node_type in ("path", "file"):
                raise RuntimeError(
                    f"Branch '{branch}' {lock_path} node '{node_name}' ({section}) "
                    f"uses forbidden local type '{node_type}'"
                )


def verify_added_lines(repo: Path, branch: str, commit: str) -> None:
    diff = run(
        ["git", "show", "--format=", "--unified=0", commit],
        cwd=repo,
    )
    current_file: str | None = None
    for line in diff.splitlines():
        if line.startswith("+++ b/"):
            current_file = line[6:]
            continue
        if line.startswith("+++ "):
            current_file = None
            continue
        if not line.startswith("+"):
            continue
        if current_file in LOCAL_CI_CONTENT_SKIP_PATHS:
            continue
        added = line[1:]
        for label, rx in LOCAL_CI_FORBIDDEN_LINE_PATTERNS:
            if rx.search(added):
                raise RuntimeError(
                    f"Branch '{branch}' commit {commit[:12]} ({current_file}) "
                    f"adds forbidden content ({label})"
                )


def verify_branch_hygiene(repo: Path, cfg: Manifest) -> None:
    if not ref_exists(repo, cfg.base):
        ensure_local_branch(repo, cfg.base)
    ordered = topo_sort_branches(cfg.branches)
    for b in ordered:
        assert_branch_allowed(b.name)
        ensure_local_branch(repo, b.name)
        parent = b.stacked_on or cfg.base
        if b.rebase:
            anc = subprocess.run(
                ["git", "merge-base", "--is-ancestor", parent, b.name],
                cwd=repo,
            )
            if anc.returncode != 0:
                raise RuntimeError(
                    f"Branch '{b.name}' does not descend from its parent '{parent}'"
                )
        else:
            mb = subprocess.run(
                ["git", "merge-base", parent, b.name],
                cwd=repo,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            if mb.returncode != 0:
                raise RuntimeError(
                    f"Branch '{b.name}' has no common ancestor with '{parent}'"
                )

        merges = run(["git", "rev-list", "--merges", f"{parent}..{b.name}"], cwd=repo)
        if merges:
            raise RuntimeError(
                f"Branch '{b.name}' contains merge commits in {parent}..{b.name}:\n{merges}"
            )
        commits_raw = run(["git", "rev-list", "--reverse", f"{parent}..{b.name}"], cwd=repo)
        commits = [c for c in commits_raw.splitlines() if c]
        if not commits:
            raise RuntimeError(
                f"Branch '{b.name}' has 0 commits on top of '{parent}' (empty branch)"
            )

        extra_sensitive: tuple[str, ...] = () if b.upstream else LOCAL_CI_EXTRA_SENSITIVE_PATTERNS

        for c in commits:
            files = run(
                ["git", "diff-tree", "--no-commit-id", "--name-only", "-r", c],
                cwd=repo,
            ).splitlines()
            for path in files:
                if is_sensitive_path(path, extra_sensitive):
                    raise RuntimeError(
                        f"Branch '{b.name}' commit {c[:12]} touches prohibited sensitive file '{path}'"
                    )
            if b.upstream:
                body = run(["git", "show", "-s", "--format=%B", c], cwd=repo)
                subject = body.splitlines()[0] if body else c
                if not re.search(r"^Signed-off-by:\s+.+<.+>", body, re.MULTILINE):
                    raise RuntimeError(
                        f"Upstreamable branch '{b.name}' commit {c[:12]} ('{subject}') "
                        f"is missing a 'Signed-off-by:' trailer"
                    )
                if not re.search(r"^Change-Id:\s+I[0-9a-f]{40}\s*$", body, re.MULTILINE):
                    raise RuntimeError(
                        f"Upstreamable branch '{b.name}' commit {c[:12]} ('{subject}') "
                        f"is missing a Gerrit 'Change-Id:' trailer"
                    )
                for path in files:
                    if any(
                        path == fp or path.startswith(fp)
                        for fp in FORBIDDEN_UPSTREAM_PATHS
                    ):
                        raise RuntimeError(
                            f"Upstreamable branch '{b.name}' commit {c[:12]} touches "
                            f"non-coreboot file '{path}'"
                        )
            else:
                verify_added_lines(repo, b.name, c)

        if not b.upstream:
            verify_flake_lock(repo, b.name, "flake.lock")
            verify_flake_lock(repo, b.name, "loom/flake.lock")

    print(f"Verified hygiene of {len(ordered)} branches on base '{cfg.base}'.")


def format_status(repo: Path, base: str, integration_ref: str) -> str:
    return run(
        ["git", "log", "--first-parent", "--oneline", f"{base}..{integration_ref}"],
        cwd=repo,
    )


def update_branch_ref(repo: Path, branch: str, sha: str, current_branch: str) -> None:
    if current_branch == branch:
        run(["git", "reset", "--hard", sha], cwd=repo)
    else:
        run(["git", "branch", "-f", branch, sha], cwd=repo)


def weave_in_worktree(
    repo: Path,
    cfg: Manifest,
    *,
    target_branch: str | None = None,
    extra_branches: Sequence[str] = (),
) -> tuple[str, str]:
    leaves = leaf_branches(cfg.branches)
    if target_branch:
        assert_branch_allowed(target_branch)
    for eb in extra_branches:
        assert_branch_allowed(eb)

    tmp_dir = Path(tempfile.mkdtemp(prefix="weave-"))
    tmp_branch = f"_weave_tmp_{os.getpid()}"
    try:
        run(["git", "worktree", "add", "-B", tmp_branch, str(tmp_dir), cfg.base], cwd=repo)
        for b in leaves:
            print(f"  weaving {b.name} ...")
            run(
                [
                    "git",
                    "merge",
                    "--no-ff",
                    "-m",
                    f"Merge branch '{b.name}' into {cfg.integration_branch}",
                    f"refs/heads/{b.name}",
                ],
                cwd=tmp_dir,
            )
        for eb in extra_branches:
            ensure_local_branch(repo, eb)
            print(f"  weaving extra branch {eb} ...")
            run(
                [
                    "git",
                    "merge",
                    "--no-ff",
                    "-m",
                    f"Merge branch '{eb}' into {cfg.integration_branch}",
                    f"refs/heads/{eb}",
                ],
                cwd=tmp_dir,
            )

        status_out = format_status(tmp_dir, cfg.base, "HEAD")
        woven_sha = run(["git", "rev-parse", "HEAD"], cwd=tmp_dir)

        if target_branch:
            current_branch = run(
                ["git", "symbolic-ref", "--quiet", "--short", "HEAD"],
                cwd=repo,
                check=False,
            )
            update_branch_ref(repo, target_branch, woven_sha, current_branch)
            if cfg.mirror_branch:
                assert_branch_allowed(cfg.mirror_branch)
                update_branch_ref(repo, cfg.mirror_branch, woven_sha, current_branch)
        return woven_sha, status_out
    finally:
        subprocess.run(
            ["git", "worktree", "remove", "--force", str(tmp_dir)],
            cwd=repo,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        subprocess.run(
            ["git", "branch", "-D", tmp_branch],
            cwd=repo,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        shutil.rmtree(tmp_dir, ignore_errors=True)


def update_manifest_text(
    manifest_path: Path,
    new_base: str,
    dropped_branches: set[str],
    reparent_map: Mapping[str, str | None],
) -> None:
    text = manifest_path.read_text()
    text = re.sub(
        r'^base\s*=\s*"[^"]+"',
        f'base = "{new_base}"',
        text,
        count=1,
        flags=re.MULTILINE,
    )
    if dropped_branches:
        blocks = re.split(r"(?=^\[\[branch\]\])", text, flags=re.MULTILINE)
        kept: list[str] = []
        for blk in blocks:
            m = re.search(r'^name\s*=\s*"([^"]+)"', blk, flags=re.MULTILINE)
            if m and m.group(1) in dropped_branches:
                continue
            for old_p, new_p in reparent_map.items():
                if new_p:
                    blk = re.sub(
                        rf'^stacked_on\s*=\s*"{re.escape(old_p)}"',
                        f'stacked_on = "{new_p}"',
                        blk,
                        flags=re.MULTILINE,
                    )
                else:
                    blk = re.sub(
                        rf'^stacked_on\s*=\s*"{re.escape(old_p)}"\n',
                        "",
                        blk,
                        flags=re.MULTILINE,
                    )
            kept.append(blk)
        text = "".join(kept)
    manifest_path.write_text(text)


def cmd_rebase(repo: Path, manifest_path: Path, cfg: Manifest, new_base: str) -> None:
    old_base = cfg.base
    if not new_base:
        print(f"Fetching latest tags from {cfg.upstream_url} ...")
        run(["git", "fetch", "--tags", cfg.upstream_url, "main"], cwd=repo)
        new_base = run(["git", "describe", "--tags", "--abbrev=0", "FETCH_HEAD"], cwd=repo)
    if not ref_exists(repo, new_base):
        raise RuntimeError(f"Target base ref '{new_base}' does not exist")

    old_base_sha = run(["git", "rev-parse", f"{old_base}^{{commit}}"], cwd=repo)
    new_base_sha = run(["git", "rev-parse", f"{new_base}^{{commit}}"], cwd=repo)
    print(
        f"Rebasing branches from {old_base} ({old_base_sha[:12]}) -> "
        f"{new_base} ({new_base_sha[:12]})"
    )

    ordered = topo_sort_branches(cfg.branches)
    old_tips: dict[str, str] = {}
    for b in ordered:
        assert_branch_allowed(b.name)
        ensure_local_branch(repo, b.name)
        old_tips[b.name] = run(["git", "rev-parse", b.name], cwd=repo)

    dropped: set[str] = set()
    reparent_map: dict[str, str | None] = {}

    current_repo_branch = run(
        ["git", "symbolic-ref", "--quiet", "--short", "HEAD"],
        cwd=repo,
        check=False,
    )
    tmp_dir = Path(tempfile.mkdtemp(prefix="weave-rebase-"))
    try:
        run(["git", "worktree", "add", "--detach", str(tmp_dir), new_base_sha], cwd=repo)
        for b in ordered:
            if not b.rebase:
                print(f"  [keep] {b.name} (rebase disabled)")
                continue

            orig_parent_name = b.stacked_on
            old_parent_sha = old_tips[orig_parent_name] if orig_parent_name else old_base_sha
            cur_parent_name = orig_parent_name
            while cur_parent_name in dropped:
                cur_parent_name = reparent_map.get(cur_parent_name)
            new_parent_ref = cur_parent_name if cur_parent_name else new_base_sha

            cherry_out = run(
                ["git", "cherry", new_parent_ref, old_tips[b.name], old_parent_sha],
                cwd=tmp_dir,
            )
            plus_commits = [
                ln for ln in cherry_out.splitlines() if ln.strip().startswith("+ ")
            ]

            if not plus_commits:
                print(f"  [drop] {b.name}: all commits already present in {new_parent_ref}")
                dropped.add(b.name)
                reparent_map[b.name] = cur_parent_name
                continue

            print(f"  [rebase] {b.name} onto {cur_parent_name or new_base} ...")
            run(["git", "checkout", "--detach", old_tips[b.name]], cwd=tmp_dir)
            run(
                ["git", "rebase", "--onto", new_parent_ref, old_parent_sha, "HEAD"],
                cwd=tmp_dir,
            )
            rebased_sha = run(["git", "rev-parse", "HEAD"], cwd=tmp_dir)
            update_branch_ref(repo, b.name, rebased_sha, current_repo_branch)

        if ref_exists(repo, "refs/heads/local-ci"):
            local_ci_sha = run(["git", "rev-parse", "refs/heads/local-ci"], cwd=repo)
            run(["git", "checkout", "--detach", local_ci_sha], cwd=tmp_dir)
            wt_manifest = tmp_dir / "loom" / "loom.toml"
            if wt_manifest.exists():
                update_manifest_text(wt_manifest, new_base, dropped, reparent_map)
                diff = run(["git", "status", "--porcelain", "loom/loom.toml"], cwd=tmp_dir)
                if diff:
                    run(["git", "add", "loom/loom.toml"], cwd=tmp_dir)
                    msg = f"loom: rebase manifest onto {new_base}"
                    if dropped:
                        msg += f"\n\nDropped upstreamed branches: {', '.join(sorted(dropped))}"
                    run(["git", "commit", "-m", msg], cwd=tmp_dir)
                    new_local_ci_sha = run(["git", "rev-parse", "HEAD"], cwd=tmp_dir)
                    update_branch_ref(repo, "local-ci", new_local_ci_sha, current_repo_branch)
                    if manifest_path.exists() and current_repo_branch != "local-ci":
                        shutil.copyfile(wt_manifest, manifest_path)
    finally:
        subprocess.run(
            ["git", "worktree", "remove", "--force", str(tmp_dir)],
            cwd=repo,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        shutil.rmtree(tmp_dir, ignore_errors=True)

    local_ci_manifest = run(["git", "show", "local-ci:loom/loom.toml"], cwd=repo)
    with tempfile.NamedTemporaryFile("w", suffix=".toml", delete=False) as tf:
        tf.write(local_ci_manifest)
        tf_path = Path(tf.name)
    try:
        new_cfg = load_manifest(tf_path)
        verify_branch_hygiene(repo, new_cfg)
        woven_sha, status_out = weave_in_worktree(
            repo, new_cfg, target_branch=new_cfg.integration_branch
        )
        print(f"Woven {new_cfg.integration_branch} at {woven_sha[:12]}:\n{status_out}")
    finally:
        tf_path.unlink(missing_ok=True)


def parse_args(argv: Sequence[str], default_manifest: Path) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        prog="loom/weave.py",
        description="Verify, weave, and rebase coreboot branches from loom.toml.",
    )
    sub = parser.add_subparsers(dest="command", required=True)

    for cmd_name in ("verify", "apply"):
        p = sub.add_parser(cmd_name)
        p.add_argument("--manifest", type=Path, default=default_manifest)
        p.add_argument("--extra-branch", action="append", default=[])

    p_rebase = sub.add_parser("rebase")
    p_rebase.add_argument("new_base", nargs="?", default="")
    p_rebase.add_argument("--manifest", type=Path, default=default_manifest)

    p_status = sub.add_parser("status")
    p_status.add_argument("--manifest", type=Path, default=default_manifest)

    return parser.parse_args(argv)


def main(argv: Sequence[str] | None = None) -> None:
    repo = Path(run(["git", "rev-parse", "--show-toplevel"], cwd=Path.cwd()))
    env_manifest = os.environ.get("LOOM_MANIFEST")
    default_manifest = Path(env_manifest) if env_manifest else repo / "loom" / "loom.toml"
    args = parse_args(sys.argv[1:] if argv is None else argv, default_manifest)
    manifest_path: Path = args.manifest
    cfg = load_manifest(manifest_path)

    if args.command == "verify":
        verify_branch_hygiene(repo, cfg)
        woven_sha, status_out = weave_in_worktree(
            repo, cfg, target_branch=None, extra_branches=args.extra_branch
        )
        print(f"Dry-run weave succeeded ({woven_sha[:12]}):\n{status_out}")
    elif args.command == "apply":
        verify_branch_hygiene(repo, cfg)
        woven_sha, status_out = weave_in_worktree(
            repo,
            cfg,
            target_branch=cfg.integration_branch,
            extra_branches=args.extra_branch,
        )
        print(f"Updated {cfg.integration_branch} -> {woven_sha[:12]}:\n{status_out}")
    elif args.command == "rebase":
        cmd_rebase(repo, manifest_path, cfg, args.new_base)
    elif args.command == "status":
        print(format_status(repo, cfg.base, cfg.integration_branch))
    else:
        raise RuntimeError(f"Unknown subcommand '{args.command}'")


if __name__ == "__main__":
    main()

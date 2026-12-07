#!/usr/bin/env python3
"""Build-graph lint: layer discipline, SCons completeness, portability, DRY.

INTENT: The deterministic half of a code audit (rules/build_layers.md,
  rules/scons_builds.md). Everything here is static: it reads source files and
  the SConstruct as text, never data and never runs the build (except the
  optional `--dry-run`, which runs `scons -n`). The judgment half (bugs,
  definitions, readability) is the /audit-code skill, which refuses to start
  until this check has no errors.
REASONING: Each check is a pattern found by hand in a real pipeline audit
  (electoral-justice, 2026-12): exhibits reading build/query, a stage reading a
  later layer, scripts run by hand with no build rule, SCons naming deleted
  scripts, hard-coded /projects paths, the same helper copied into five files.
  Paths are found as string literals; a path built at runtime is invisible, so
  silence is not proof (the audit lanes cover the rest).
ASSUMES: build paths appear in code as literals starting with "build/<layer>/"
  (optionally prefixed by "#", "./" or a root variable joined with "/").

Severity: errors gate /audit-code; warnings and info do not.

Exemption: a line containing `check_build: allow` is skipped (say why on it).

Usage:
    python3 check_build.py [<slug>] [--json] [--full] [--dry-run]
"""
from __future__ import annotations

import argparse
import ast
import hashlib
import re
import subprocess
from collections import defaultdict
from pathlib import Path

from _lint_common import Findings, WORKSPACE, emit, find_repos, read

# Pipeline order. A script may read its own layer or earlier ones.
# query/prep/merge are linking layers between clean and assemble.
LAYER_RANK = {
    "raw": 0, "clean": 1, "query": 2, "prep": 2, "merge": 2,
    "intermediate": 3, "assemble": 4,
    "analysis": 5, "table": 5, "figure": 5, "paper": 5, "map": 5,
}
# Terminal layers: read assemble (and each other's outputs), never earlier.
EXHIBIT_LAYERS = {"analysis", "table", "figure", "paper", "map"}
# What an exhibit may read: assemble plus the terminal layers' own outputs.
EXHIBIT_MAY_READ = {"assemble", "analysis", "table", "figure", "paper", "map"}
CODE_EXT = (".py", ".R", ".r")
SKIP_DIRS = {"__pycache__", "claude", "audit", "scratch", "attic", "archive", "old"}
LIB_DIRS = {"lib"}

BUILD_LIT = re.compile(r"""["'](?:#|\./)?build/([a-z_]+)/([^"'\s{}%*]+)["']""")
ABS_PATH = re.compile(r"""["'](/projects/|/workspace/|/home/|/fp/|~/|/Users/)[^"']*["']""")
WRITE_HINT = re.compile(
    r"to_csv|to_parquet|to_json|to_stata|to_excel|fwrite|write_parquet|write_csv|"
    r"saveRDS|save_tt|ggsave|savefig|pdf\(|png\(|write_text|write_bytes|"
    r"""open\([^)]*["'][wa]["']|\bOUT\w*\s*=|\w*_OUT\s*=|output\w*\s*=|sink\(|writeLines""")
ALLOW = "check_build: allow"


def code_lines(text: str, ext: str):
    """(lineno, line) pairs with full-line comments dropped."""
    mark = "#"
    for i, line in enumerate(text.splitlines(), 1):
        s = line.lstrip()
        if s.startswith(mark) or ALLOW in line:
            continue
        yield i, line


def iter_code(repo: Path):
    src = repo / "source"
    if not src.is_dir():
        return
    for p in sorted(src.rglob("*")):
        if p.suffix in CODE_EXT and p.is_file() and not (set(p.relative_to(src).parts[:-1]) & SKIP_DIRS):
            yield p


def layer_of(repo: Path, p: Path) -> str | None:
    parts = p.relative_to(repo / "source").parts
    return parts[0] if len(parts) > 1 else None


def io_paths(p: Path):
    """(reads, writes): sets of (layer, relpath) build literals in a script."""
    reads, writes = set(), set()
    for _, line in code_lines(read(p), p.suffix):
        for m in BUILD_LIT.finditer(line):
            key = (m.group(1), m.group(2))
            (writes if WRITE_HINT.search(line) else reads).add(key)
    # A path the script writes anywhere is its output, not an input.
    return reads - writes, writes


# ---------------------------------------------------------------------------
# Layer discipline
# ---------------------------------------------------------------------------

def lint_layers(repo: Path, f: Findings, io: dict):
    for p, (reads, writes) in io.items():
        layer = layer_of(repo, p)
        rel = str(p.relative_to(repo))
        if layer not in LAYER_RANK:
            continue
        own = LAYER_RANK[layer]
        for rl, rp in sorted(reads - writes):
            if rl not in LAYER_RANK:
                continue
            if layer in EXHIBIT_LAYERS and rl not in EXHIBIT_MAY_READ:
                f.err("build.exhibit-reads-past-assemble",
                      f"exhibit reads build/{rl}/{rp}; exhibits read build/assemble only "
                      "(add the column to an assemble table)", rel)
            elif LAYER_RANK[rl] > own and layer not in EXHIBIT_LAYERS:
                f.err("build.reads-later-layer",
                      f"{layer}/ script reads build/{rl}/{rp}, a later layer (circular pipeline)", rel)
        for wl, wp in sorted(writes):
            if wl in LAYER_RANK and wl != layer and layer not in EXHIBIT_LAYERS:
                f.warn("build.writes-other-layer",
                       f"{layer}/ script writes build/{wl}/{wp}; outputs go to build/{layer}/", rel)


def lint_assemble_grain(repo: Path, f: Findings, io: dict):
    """One assemble table per grain, named by the grain alone."""
    outs = defaultdict(set)
    for p, (_, writes) in io.items():
        if layer_of(repo, p) == "assemble":
            for wl, wp in writes:
                if wl == "assemble":
                    outs[Path(wp).name.split(".")[0]].add(str(p.relative_to(repo)))
    for stem, scripts in sorted(outs.items()):
        if "__" in stem or re.search(r"_(19|20)\d\d$", stem):
            f.warn("build.assemble-not-grain-name",
                   f"build/assemble/{stem}: assemble tables are named by grain alone "
                   "(qualified or per-year parts belong in build/intermediate/)", sorted(scripts)[0])
        if len(scripts) > 1:
            f.err("build.assemble-multiple-writers",
                  f"build/assemble/{stem} is written by {len(scripts)} scripts: {sorted(scripts)}")
    # Same grain under two file types (x.csv and x.parquet) = two tables per grain.
    adir = repo / "build" / "assemble"
    if adir.is_dir():
        stems = defaultdict(list)
        for q in adir.iterdir():
            if q.is_file():
                stems[q.name.split(".")[0]].append(q.name)
        for stem, names in stems.items():
            if len(names) > 1:
                f.warn("build.assemble-duplicate-formats",
                       f"build/assemble has {sorted(names)}: one file per grain")


# ---------------------------------------------------------------------------
# SCons completeness
# ---------------------------------------------------------------------------

def scons_calls(text: str):
    """Yield the text of each top-level env.<Builder>(...) call."""
    for m in re.finditer(r"env\.\w+\(", text):
        depth, i = 0, m.end() - 1
        while i < len(text):
            c = text[i]
            if c == "(":
                depth += 1
            elif c == ")":
                depth -= 1
                if depth == 0:
                    yield text[m.start():i + 1]
                    break
            i += 1


def lint_scons(repo: Path, f: Findings, io: dict, dry_run: bool):
    sc = repo / "SConstruct"
    if not sc.exists():
        return
    text = "\n".join(l for l in read(sc).splitlines() if not l.lstrip().startswith("#"))
    # 1. SConstruct names a script that does not exist.
    # Skip paths wrapped in a helper call (e.g. c('source/x.R') joining
    # another repo's root): they do not resolve against this repo.
    for m in re.finditer(r"""(?<!\w\()["']#?(source/[^"'{}\s]+\.(?:py|R|r|sh))["']""", text):
        if not (repo / m.group(1)).exists():
            f.err("build.scons-missing-script", f"SConstruct names {m.group(1)}, which does not exist", "SConstruct")
    calls = list(scons_calls(text))
    # 2. Scripts with no build rule (their outputs are hand-made).
    for p, (_, writes) in io.items():
        layer = layer_of(repo, p)
        if layer in LIB_DIRS or layer not in LAYER_RANK or not writes:
            continue
        rel = str(p.relative_to(repo))
        if rel not in text and p.stem not in text:
            f.warn("build.script-without-rule",
                   "writes build outputs but SConstruct has no rule for it "
                   "(dead, or run by hand: add a rule or delete it)", rel)
            continue
        # 3. Literal inputs missing from the script's own rule.
        rule = next((c for c in calls if rel in c), None)
        if rule is None:
            continue
        reads = io[p][0] - writes
        for rl, rp in sorted(reads):
            if f"build/{rl}/{rp}" not in rule and Path(rp).name not in rule:
                f.warn("build.undeclared-input",
                       f"reads build/{rl}/{rp} but its SConstruct rule does not list it "
                       "(SCons will not rebuild it when the input changes)", rel)
    if dry_run:
        r = subprocess.run(["scons", "-n", "-Q", "."], cwd=repo, capture_output=True, text=True, timeout=900)
        if r.returncode != 0:
            tail = (r.stderr or r.stdout).strip().splitlines()[-3:]
            f.err("build.scons-dry-run-fails", "scons -n fails: " + " | ".join(tail), "SConstruct")


# ---------------------------------------------------------------------------
# Portability
# ---------------------------------------------------------------------------

def lint_abs_paths(repo: Path, f: Findings):
    for p in iter_code(repo):
        rel = str(p.relative_to(repo))
        for i, line in code_lines(read(p), p.suffix):
            m = ABS_PATH.search(line)
            if m and ".libPaths" in line:
                f.warn("build.absolute-libpath",
                       f"line {i}: machine-specific library path {m.group(0)[:50]} "
                       "(set R_LIBS in the environment instead)", rel)
            elif m:
                f.err("build.absolute-path",
                      f"line {i}: machine-specific path {m.group(0)[:70]} "
                      "(resolve from the repo root or a config variable)", rel)


# ---------------------------------------------------------------------------
# Version traps
# ---------------------------------------------------------------------------

BUILTIN_AGG = re.compile(r"\.(?:agg|aggregate|apply|transform)\(\s*(sum|max|min|len)\s*[,)]")


def lint_version_traps(repo: Path, f: Findings):
    """Python builtins passed to pandas aggregations: older pandas swapped in
    its own method; newer pandas calls the builtin (string sum -> 0 + str
    TypeError, NaN handling differs). Use the string name ("sum")."""
    for p in iter_code(repo):
        if p.suffix != ".py":
            continue
        rel = str(p.relative_to(repo))
        for i, line in code_lines(read(p), p.suffix):
            m = BUILTIN_AGG.search(line)
            if m:
                f.err("build.builtin-agg",
                      f'line {i}: pandas aggregation with builtin {m.group(1)}; use "{m.group(1) if m.group(1) != "len" else "size"}"', rel)


# ---------------------------------------------------------------------------
# DRY: helpers outside lib/, duplicated functions
# ---------------------------------------------------------------------------

def py_functions(p: Path):
    try:
        tree = ast.parse(read(p))
    except SyntaxError:
        return []
    out = []
    for node in tree.body:
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
            body = node.body
            if body and isinstance(body[0], ast.Expr) and isinstance(getattr(body[0], "value", None), ast.Constant):
                body = body[1:]  # ignore the docstring
            n = (node.end_lineno or node.lineno) - node.lineno + 1
            sig = hashlib.md5("".join(ast.dump(b) for b in body).encode()).hexdigest()
            out.append((node.name, n, sig))
    return out


def lint_dry(repo: Path, f: Findings, io: dict, min_lines: int = 5):
    py = [p for p in iter_code(repo) if p.suffix == ".py"]
    # Helper modules: no build outputs, imported by scripts in another layer.
    stems = {p.stem: p for p in py}
    importers = defaultdict(set)
    for p in py:
        for m in re.finditer(r"^\s*(?:from\s+(\w+)\s+import|import\s+(\w+))", read(p), re.M):
            name = m.group(1) or m.group(2)
            if name in stems and stems[name] != p:
                importers[name].add(layer_of(repo, p))
    for name, layers in importers.items():
        p = stems[name]
        own = layer_of(repo, p)
        if name == "path" or own in LIB_DIRS or io.get(p, (set(), set()))[1]:
            continue
        if layers - {own}:
            f.warn("build.helper-outside-lib",
                   f"module imported from {sorted(l for l in layers if l)} but lives in source/{own}/; "
                   "shared helpers go in source/lib/", str(p.relative_to(repo)))
    # Identical function bodies in two or more files.
    by_sig = defaultdict(list)
    by_name = defaultdict(set)
    for p in py:
        for name, n, sig in py_functions(p):
            if n >= min_lines:
                by_sig[sig].append((str(p.relative_to(repo)), name))
            by_name[name].add(str(p.relative_to(repo)))
    for sig, locs in by_sig.items():
        files = sorted({l[0] for l in locs})
        if len(files) > 1:
            f.warn("build.duplicate-function",
                   f"identical body in {len(files)} files: " + ", ".join(f"{a}:{b}" for a, b in sorted(locs)),
                   files[0])
    for name, files in by_name.items():
        if len(files) >= 3 and not name.startswith("_") and name not in {"main", "run", "load", "parse_args"}:
            f.note("build.same-name-function",
                   f"def {name} in {len(files)} files (copies that may have drifted): {sorted(files)}")


# ---------------------------------------------------------------------------

# Shared workspace packages a pipeline may need (research-kit/docker/claude-sandbox/run.sh
# puts them on PYTHONPATH / R_LIBS_USER in the sandbox; the host installs them once).
SHARED_PKGS = {
    "diarios": ("py", re.compile(r"^\s*(?:import|from)\s+diarios\b", re.M)),
    "llmkit": ("py", re.compile(r"^\s*(?:import|from)\s+llmkit\b", re.M)),
    "lstools": ("R", re.compile(r"library\(\s*lstools\s*\)|lstools::")),
}


def lint_shared_packages(repos, wf: Findings):
    """Error when code in the selected repos uses a shared package this
    environment cannot load, so a missing install surfaces before a build fails."""
    used = defaultdict(list)
    for repo in repos:
        for p in iter_code(repo):
            text = read(p)
            for name, (_, pat) in SHARED_PKGS.items():
                if pat.search(text):
                    used[name].append(p)
    for name, paths in sorted(used.items()):
        lang = SHARED_PKGS[name][0]
        cmd = (["python3", "-c", f"import {name}"] if lang == "py"
               else ["Rscript", "-e", f"suppressMessages(library({name}))"])
        try:
            ok = subprocess.run(cmd, capture_output=True, timeout=120).returncode == 0
        except (FileNotFoundError, subprocess.TimeoutExpired):
            ok = False
        if not ok:
            wf.err("env.shared-package-missing",
                   f"{name} ({lang}) is used by {len(paths)} script(s) but cannot be "
                   f"loaded here; see research-kit/docker/claude-sandbox/run.sh "
                   f"(sandbox) or install it from <workspace>/packages/{name} (host)",
                   str(paths[0]))


def lint_repo(repo: Path, workspace: Path, dry_run: bool) -> Findings:
    f = Findings(scope=str(repo.relative_to(workspace)))
    io = {p: io_paths(p) for p in iter_code(repo)}
    lint_layers(repo, f, io)
    lint_assemble_grain(repo, f, io)
    lint_scons(repo, f, io, dry_run)
    lint_abs_paths(repo, f)
    lint_version_traps(repo, f)
    lint_dry(repo, f, io)
    return f


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("slug", nargs="?", help="project or pipeline slug (default: all)")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--full", action="store_true")
    ap.add_argument("--dry-run", action="store_true", help="also run `scons -n` (slow)")
    ap.add_argument("--workspace", type=Path, default=WORKSPACE)
    args = ap.parse_args()
    workspace = args.workspace.expanduser().resolve()
    repos = find_repos(workspace, args.slug)
    wf = Findings(scope="workspace")
    if not repos:
        wf.err("workspace.no-repos", f"no repo matches {args.slug!r} under {workspace}")
    fs = [lint_repo(r, workspace, args.dry_run) for r, _ in repos if (r / "source").is_dir()]
    lint_shared_packages([r for r, _ in repos if (r / "source").is_dir()], wf)
    emit(wf, fs, as_json=args.json, full=args.full, title="Build-graph lint report")


if __name__ == "__main__":
    main()

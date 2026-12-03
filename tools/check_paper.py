#!/usr/bin/env python3
"""Paper lint: prose style, citations and number macros in one report.

INTENT: The deterministic gate for paper audits (/check paper; /audit-paper
  refuses to start while this has errors). Runs the three existing paper
  linters on one project and merges their findings into the shared lint
  report shape, so a caller reads one exit code and one JSON.
REASONING: The linters already exist (style_lint.py, citations.py,
  check_macros.py); this only sequences them and normalises severity.
  style_lint findings of severity "error" are errors, "warning" are warnings;
  its "info" findings are dropped (too many to gate on).
ASSUMES: the paper build is paper/paper.tex unless --build names another
  driver (path relative to the repo); style_lint follows \\input itself only
  for the file it is given, so every .tex under paper/ is linted when no
  driver is found.

Exit code: 1 if any error, else 0 (as check_docs / check_build).
JSON: {"workspace": {...}, "repos": [{"scope", "errors", "warnings", "info"}]};
  each finding has code ("paper.style.<rule>", "paper.cite.*", "paper.macros.*"),
  msg and path.

Usage:
    python3 check_paper.py <slug> [--build paper/oe.tex] [--json] [--full]
"""
from __future__ import annotations

import argparse
import json
import subprocess
import sys
from pathlib import Path

from _lint_common import Findings, WORKSPACE, emit, find_repos

TOOLS = Path(__file__).resolve().parent


def run_json(cmd: list[str], cwd: Path):
    r = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True)
    try:
        return json.loads(r.stdout), None
    except json.JSONDecodeError:
        return None, (r.stderr or r.stdout).strip().splitlines()[-1:] or ["no output"]


def merge_lint(f: Findings, payload: dict, prefix: str):
    """Copy check_docs-shaped findings (citations.py, check_macros.py) into f."""
    for repo in payload.get("repos", []) + [payload.get("workspace", {})]:
        for level, add in (("errors", f.err), ("warnings", f.warn), ("info", f.note)):
            for e in repo.get(level, []):
                add(f"{prefix}.{e['code']}", e["msg"], e.get("path"))


def lint_style(f: Findings, repo: Path, build: str | None):
    targets = [build] if build else (["paper/paper.tex"] if (repo / "paper/paper.tex").exists()
                                     else [str(p.relative_to(repo)) for p in sorted((repo / "paper").glob("*.tex"))])
    if not targets:
        f.note("paper.no-paper", "no paper/*.tex found; style lint skipped")
        return
    out, err = run_json([sys.executable, str(TOOLS / "style_lint.py"), *targets,
                         "--format", "json", "--severity", "warning"], repo)
    if out is None:
        f.err("paper.style.tool-failed", f"style_lint.py failed: {err}")
        return
    for e in out:
        path = f"{e['file']}:{e['line']}"
        msg = f"{e['message']}" + (f" ({e['suggestion']})" if e.get("suggestion") else "")
        (f.err if e["severity"] == "error" else f.warn)(f"paper.style.{e['rule']}", msg, path)


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("slug")
    ap.add_argument("--build", help="paper driver .tex relative to the repo (default paper/paper.tex)")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--full", action="store_true")
    ap.add_argument("--workspace", type=Path, default=WORKSPACE)
    args = ap.parse_args()
    workspace = args.workspace.expanduser().resolve()
    wf = Findings(scope="workspace")
    repos = find_repos(workspace, args.slug)
    if not repos:
        wf.err("workspace.no-repos", f"no repo matches {args.slug!r} under {workspace}")
        emit(wf, [], as_json=args.json, full=args.full, title="Paper lint report")
    repo = repos[0][0]
    f = Findings(scope=str(repo.relative_to(workspace)))
    lint_style(f, repo, args.build)
    for tool, prefix in (("citations.py", "paper.cite"), ("check_macros.py", "paper.macros")):
        out, err = run_json([sys.executable, str(TOOLS / tool), args.slug, "--json",
                             "--workspace", str(workspace)], repo)
        if out is None:
            f.err(f"{prefix}.tool-failed", f"{tool} failed: {err}")
        else:
            merge_lint(f, out, prefix)
    emit(wf, [f], as_json=args.json, full=args.full, title="Paper lint report")


if __name__ == "__main__":
    main()

"""Check references for cycle declarations and for closing a removed worktree.

Keep forge identity and evidence validation independent of ledger state.
"""
from __future__ import annotations

import re
from typing import Dict

from gates_jsonl import git

# Stages a declaration may prove, with the reference kinds each accepts.
# source: owner decision 4 (2026-10-13): "a declaration with a checkable ref
# (sha, PR URL, memory id)"; the check is a command by engineering-loop step 0.
DECLARABLE = {"check": ("command",), "refine": ("sha", "url", "memory"),
              "benchmark": ("sha", "url", "memory", "n/a")}
# Match the entire namespace. A lazy match leaves GitLab's /-/ separator
# with the resource rather than treating "-" as the name of the project.
_PROJECT = r"(?P<owner>[\w.-]+(?:/[\w.-]+)*?)/(?P<repo>[\w.-]+?)"
_URL = re.compile(r"(?P<scheme>https?)://(?P<host>[\w.-]+(?::\d+)?)/" + _PROJECT
                  + r"/(?P<kind>pulls?|(?:-/)?(?:issues|merge_requests))/\d+/?")
SHA = re.compile(r"^[0-9a-f]{7,40}$")
# A web origin includes its port. An SSH transport port is not a web port.
_REMOTE = re.compile(r"(?:(?P<scheme>https?)://(?:[^@/]+@)?(?P<web>[\w.-]+(?::\d+)?)/"
                     r"|ssh://(?:[^@/]+@)?(?P<ssh>[\w.-]+)(?::\d+)?/"
                     r"|[^@/:]+@(?P<scp>[\w.-]+):)" + _PROJECT + r"(?:\.git)?/?")


class DeclareRefused(Exception):
    """A declaration that does not meet the evidence contract."""


def _web_origin(scheme: str, authority: str) -> str:
    """Compare explicit and implicit web ports without conflating HTTP and HTTPS."""
    host, _, port = authority.partition(":")
    port = port or ("443" if scheme == "https" else "80")
    if len(port) > 5 or not 1 <= int(port) <= 65535:
        raise DeclareRefused("invalid forge web port")
    return f"{scheme}://{host.lower()}:{port}"


def _origin_repo(cwd: str) -> tuple:
    """(web origin, owner, repository), lower case (host and repository names are
    case-insensitive), of the repository the origin remote points at, on whatever
    host that is; DeclareRefused when origin is absent or unparseable."""
    remote = git(cwd, "remote", "get-url", "origin")
    match = _REMOTE.fullmatch(remote.stdout.strip()) if remote.returncode == 0 else None
    if match is None:
        raise DeclareRefused(f"the repository at {cwd} has no origin remote to bind a pull request to")
    host = match["web"] or match["ssh"] or match["scp"]
    web = _web_origin(match["scheme"] or "https", host)
    return web, match["owner"].lower(), match["repo"].lower()


def check_forge_url(cwd: str, url: str, *, declaration: bool = False) -> None:
    """A disposed close needs a PR of origin. Declarations may also cite issues
    and retain the established cross-repository GitHub references."""
    match = _URL.fullmatch(url) if isinstance(url, str) else None
    kind = "pull-request or issue" if declaration else "pull-request"
    if match is None or (not declaration and match["kind"].endswith("issues")):
        raise DeclareRefused(f"{url!r} is not a {kind} URL")
    web = _web_origin(match["scheme"], match["host"])
    github = web == "https://github.com:443" and "/" not in match["owner"]
    if declaration and github and match["kind"] in ("pull", "issues"):
        return
    origin = _origin_repo(cwd)
    if (web, match["owner"].lower(), match["repo"].lower()) != origin:
        label = "reference" if declaration else "pull request"
        raise DeclareRefused(f"{url} is not a {label} of origin ({'/'.join(origin)})")


def kind_and_ref(cwd: str, stage: str, ref: Dict) -> tuple:
    """The single (kind, value) given, checked; DeclareRefused otherwise."""
    given = [(k, v) for k, v in ref.items() if v not in (None, "")]
    if len(given) != 1:
        raise DeclareRefused("give exactly one of --command, --sha, --url, --memory-id, --not-applicable")
    kind, value = given[0]
    if kind not in DECLARABLE[stage]:
        raise DeclareRefused(f"stage {stage} accepts {', '.join(DECLARABLE[stage])}, not {kind}")
    if kind == "sha" and not (SHA.match(value) and git(cwd, "cat-file", "-e", f"{value}^{{commit}}").returncode == 0):
        raise DeclareRefused(f"{value!r} is not a commit of the repository at {cwd}")
    if kind == "url":
        check_forge_url(cwd, value, declaration=True)
    if kind == "memory" and not (isinstance(value, int) and not isinstance(value, bool) and value > 0):
        raise DeclareRefused("--memory-id must be the positive integer Cortex `remember` returned")
    return kind, value.strip() if isinstance(value, str) else value

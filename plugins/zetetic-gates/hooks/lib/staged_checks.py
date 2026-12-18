#!/usr/bin/env python3
"""Run bundled file checkers on frozen index blobs, without changing the checkout.

Git's ls-files --stage object IDs and cat-file preserve the index preimage.
Checker selection/config semantics come from craftsmanship-checker.sh and
redaction-checker.sh; --files applies their existing path filters.
"""
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import sys
import tempfile

CHECKERS = ('craftsmanship-checker.sh', 'redaction-checker.sh')
HUNK = re.compile(rb'^@@ -[0-9]+(?:,[0-9]+)? \+([0-9]+)(?:,([0-9]+))? @@[^\n]*\n', re.MULTILINE)
CONFIGS = ('.craftsmanship.conf', '.claude/craftsmanship.conf', '.zetetic.conf')
REGULAR_MODES = {'100644', '100755'}  # gitformat-index: regular file modes.
CONTROL_BYTE = re.compile(rb'[\x00-\x1f\x7f]')


class InvalidIndexPath(ValueError):
    """An index pathname cannot be represented safely by the checker protocol."""


def environment():
    """Do not let the caller's Git directory/index override the disposable repo."""
    env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}
    env.update(GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=os.devnull)
    return env


def git(repo, args, env):
    result = subprocess.run(['git', '-C', str(repo), *args], env=env,
                            capture_output=True, check=False)
    if result.returncode:
        raise ValueError(result.stderr.decode(errors='replace').strip())
    return result.stdout


def _entries(raw):
    entries = {}
    for record in raw.split(b'\0'):
        if not record:
            continue
        metadata, raw_path = record.split(b'\t', 1)
        mode, oid, stage = metadata.decode('ascii').split()
        if stage != '0':
            raise ValueError('Unmerged index cannot be checked')
        path = os.fsdecode(raw_path)
        parts = PurePosixPath(path).parts
        if not parts or '..' in parts or '.git' in parts or path.startswith('/'):
            raise ValueError(f'Unsafe index path: {path!r}')
        entries[path] = (mode, oid)
    return entries


def _staged_names(raw):
    """Check only paths passed from the snapshot to the checkers."""
    names = []
    for path in raw.split(b'\0'):
        if not path:
            continue
        name = os.fsdecode(path)
        if CONTROL_BYTE.search(path):
            raise InvalidIndexPath(f'Index path contains a control character: {name!r}')
        names.append(name)
    return names


def _scope(raw):
    """New-line spans by checker. Missing hunk evidence means a full check.

    Structural spans include the deletion site: removing a boundary can join
    two functions. Prose excludes deletion points, but the lines between edits
    which change code-fence parity must be reclassified by the prose scanner.
    """
    parts = HUNK.split(raw)
    if len(parts) == 1:
        return None
    structure, prose = [], []
    reclassify = None
    for i in range(1, len(parts), 3):
        start, length, body = parts[i:i + 3]
        start, length = int(start), int(length or b'1')
        if length:
            span = f'{start}-{start + length - 1}'
            structure.append(span)
            prose.append(span)
        else:
            point = max(1, start)
            structure.append(f'{point}-{point}')
        fences = sum(line.startswith((b'+```', b'-```')) for line in body.split(b'\n'))
        if fences % 2 == 0:
            continue
        if reclassify is None:
            reclassify = start + (length or 1)
            continue
        end = start - int(bool(length))
        if reclassify <= end:
            prose.append(f'{reclassify}-{end}')
        reclassify = None
    if reclassify is not None:
        prose.append(f'{reclassify}-')  # through the end of the document
    return structure, prose


def _ranges(repo, env, ref, names):
    """Compute each diff once, using the same HEAD and index window as freeze.

    Each record uses a literal path, escaped as in tools/lib/diff-scope.sh.
    Absence of a record means no reliable scope: report the entire file.
    """
    records = {checker: [] for checker in CHECKERS}
    for name in names:
        raw = git(repo, ['--literal-pathspecs', 'diff', '--cached', '--no-color', '--no-ext-diff',
                         '--no-textconv', '-U0', '--inter-hunk-context=0',
                         '--diff-filter=ACMR', *ref, '--', name], env)
        scopes = _scope(raw)
        if scopes is None:
            continue
        key = name.replace('%', '%25').replace(':', '%3A').replace(';', '%3B')
        for checker, spans in zip(CHECKERS, scopes):
            records[checker].append(f'{key}:{",".join(spans)}')
    return {checker: ';'.join(rows) for checker, rows in records.items()}


def _source_index(repo, env):
    """Ask Git for this worktree's index. Resolve a caller-supplied path
    before Git changes directories; do not put it in the snapshot repo.
    """
    raw = git(repo, ['rev-parse', '--git-path', 'index'], env)
    return repo / os.fsdecode(raw.removesuffix(b'\n'))


def _copy_index(source, target):
    """Git replaces the index atomically. Read a single open file, not a
    sequence of live path lookups. A new repository may have no index yet.
    """
    try:
        index = source.open('rb')
    except FileNotFoundError:
        return
    with index, target.open('xb') as copy:
        shutil.copyfileobj(index, copy)
    target.chmod(0o400)


def _selection(repo, env):
    """All selection and reporting inputs use the same private index and HEAD."""
    entries = git(repo, ['ls-files', '--stage', '-z'], env)
    parsed = _entries(entries)
    head = subprocess.run(['git', '-C', str(repo), 'rev-parse', '--verify', 'HEAD'],
                          env=env, capture_output=True)
    ref = [head.stdout.decode().strip()] if head.returncode == 0 else []
    changed = git(repo, ['diff', '--cached', '--name-only', '-z', '--diff-filter=ACMR',
                         *ref, '--'], env)
    names = _staged_names(changed)
    return entries, parsed, names, _ranges(repo, env, ref, names)


def freeze(repo, env):
    """Check one immutable index. If a later revision is pending, request a retry."""
    override = os.environ.get('GIT_INDEX_FILE')
    live = dict(env, GIT_INDEX_FILE=os.path.abspath(override)) if override else env
    source = _source_index(repo, live)
    with tempfile.TemporaryDirectory(prefix='zetetic-selection-') as directory:
        private = Path(directory) / 'index'
        _copy_index(source, private)
        frozen = dict(env, GIT_INDEX_FILE=str(private), GIT_OPTIONAL_LOCKS='0')
        entries, parsed, names, ranges = _selection(repo, frozen)
    if entries != git(repo, ['ls-files', '--stage', '-z'], live):
        raise ValueError('Index changed during snapshot; rerun the gate')
    return (parsed, names), ranges


def _materialize(repo, snapshot, selection, env):
    entries, changed = selection
    for name in dict.fromkeys([*changed, *CONFIGS]):
        if name not in entries:
            continue
        mode, oid = entries[name]
        if mode not in REGULAR_MODES:
            if name in CONFIGS:
                raise ValueError(f'Nonregular project config refused: {name}')
            kind = 'symlink' if mode == '120000' else 'gitlink'
            print(f'Skipping {kind} index entry without dereferencing: {name}')
            continue
        path = snapshot / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(git(repo, ['cat-file', 'blob', oid], env))
        path.chmod(0o755 if mode == '100755' else 0o644)
    return [name for name in changed if entries.get(name, ('',))[0] in REGULAR_MODES]


def _check(plugin, snapshot, names, scopes):
    env = environment()
    env['ZETETIC_DIFF_ROOT'] = str(snapshot)
    if not names:
        return 0
    status = 0
    for script, ranges in scopes.items():
        env['ZETETIC_DIFF_RANGES'] = ranges
        path = plugin / 'tools' / script
        if not path.is_file():
            raise ValueError(f'Missing checker: {path}')
        result = subprocess.run(['bash', str(path), '--files', *names], cwd=snapshot,
                                env=env, check=False)
        if result.returncode not in (0, 1):
            status = 2
        elif result.returncode:
            status = max(status, 1)
    return status


def check_staged(plugin, repo, checker=None):
    env = environment()
    repo = Path(git(repo, ['rev-parse', '--show-toplevel'], env).decode().strip())
    selection, scopes = freeze(repo, env)
    if checker is not None:
        if checker not in CHECKERS:
            raise ValueError(f'Unknown staged checker: {checker}')
        scopes = {checker: scopes[checker]}
    with tempfile.TemporaryDirectory(prefix='zetetic-index-') as directory:
        snapshot = Path(directory)
        git(snapshot, ['init', '-q', '--template='], env)
        names = _materialize(repo, snapshot, selection, env)
        return _check(plugin, snapshot, names, scopes)


def main():
    try:
        if len(sys.argv) not in (3, 4):
            raise ValueError('usage: staged_checks.py PLUGIN_ROOT TARGET_REPO [CHECKER]')
        return check_staged(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), *sys.argv[3:])
    except InvalidIndexPath as exc:
        # An unsupported staged name is a blocking finding, not a checker outage.
        print(f'Staged checks: {exc}', file=sys.stderr)
        return 1
    except (OSError, ValueError) as exc:
        print(f'Staged checks: {exc}', file=sys.stderr)
        return 2


if __name__ == '__main__':
    sys.exit(main())

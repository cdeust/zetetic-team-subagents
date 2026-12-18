"""Actual checker contracts against index content rather than unstaged edits."""
import os
from pathlib import Path
import subprocess
import sys

import pytest

ROOT = Path(__file__).resolve().parents[1]
RUNNER = ROOT / 'hooks/lib/staged_checks.py'
BAD_FUNCTION = 'def f(' + ','.join('abcde') + '):\n    return a\n'


def git(repo, *args):
    return subprocess.run(['git', '-C', str(repo), *args], check=True, capture_output=True)


@pytest.fixture
def repo(tmp_path):
    git(tmp_path, 'init', '-q', '--template=')
    return tmp_path


def run(repo):
    env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}
    env.update(ZETETIC_PROFILE='strict', CRAFTSMANSHIP_PROFILE='standard')
    return subprocess.run([sys.executable, str(RUNNER), str(ROOT), str(repo)],
                          env=env, text=True, capture_output=True)


@pytest.mark.parametrize('case', [
    ('source file.py', BAD_FUNCTION, 'value = 1\n', 'PARAM_COUNT'),
    ('README.md', 'We delve into this topic.\n', 'Project documentation.\n', 'BANNED_WORD'),
])
def test_index_violation_blocks_clean_worktree(repo, case):
    filename, bad, good, marker = case
    path = repo / filename
    path.write_text(bad)
    git(repo, 'add', '--', filename)
    path.write_text(good)
    before = git(repo, 'diff', '--cached').stdout
    result = run(repo)
    assert result.returncode == 1, result.stderr + result.stdout
    assert marker in result.stdout
    assert path.read_text() == good
    assert git(repo, 'diff', '--cached').stdout == before


@pytest.mark.parametrize('filename,bad,good', [
    ('source file.py', BAD_FUNCTION, 'value = 1\n'),
    ('README.md', 'We delve into this topic.\n', 'Project documentation.\n'),
])
def test_index_clean_ignores_worktree_violation(repo, filename, bad, good):
    path = repo / filename
    path.write_text(good)
    git(repo, 'add', '--', filename)
    path.write_text(bad)
    result = run(repo)
    assert result.returncode == 0, result.stderr + result.stdout
    assert path.read_text() == bad


def test_indexed_policy_preserved_despite_unstaged_override(repo):
    (repo / '.craftsmanship.conf').write_text('PARAM_MAX=4\n')
    (repo / 'source.py').write_text(BAD_FUNCTION)
    git(repo, 'add', '.')
    (repo / '.craftsmanship.conf').write_text('SEV_PARAM_COUNT=off\n')
    result = run(repo)
    assert result.returncode == 1, result.stdout + result.stderr
    assert 'PARAM_COUNT' in result.stdout


def test_symlink_never_dereferenced_and_binary_unchanged(repo, tmp_path):
    external = tmp_path / 'external'
    external.write_text(BAD_FUNCTION)
    (repo / 'link.py').symlink_to(external)
    (repo / 'image.png').write_bytes(b'\x00\xffbinary')
    git(repo, 'add', '--', 'link.py', 'image.png')
    result = run(repo)
    assert result.returncode == 0, result.stdout + result.stderr
    assert 'symlink' in result.stdout
    assert (repo / 'link.py').is_symlink()
    assert (repo / 'image.png').read_bytes() == b'\x00\xffbinary'


def test_config_symlink_refuses(repo):
    (repo / 'policy').write_text('SEV_PARAM_COUNT=off\n')
    (repo / '.craftsmanship.conf').symlink_to('policy')
    git(repo, 'add', '.')
    result = run(repo)
    assert result.returncode == 2
    assert 'config' in result.stderr


def test_empty_index(repo):
    assert run(repo).returncode == 0


def _stage(repo, filename, before, after):
    path = repo / filename
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(before, encoding='utf-8')
    git(repo, 'add', '--', filename)
    git(repo, '-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'commit', '-qm', 'base')
    path.write_text(after, encoding='utf-8')
    git(repo, 'add', '--', filename)
    return path


def _direct(repo, checker):
    env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}
    env.update(ZETETIC_PROFILE='strict', CRAFTSMANSHIP_PROFILE='strict')
    script = ROOT / 'tools' / f'{checker}-checker.sh'
    return subprocess.run(['bash', str(script), '--staged'], cwd=repo, env=env, text=True, capture_output=True)


@pytest.mark.parametrize('case', [
    ('redaction', 'docs/note.md', 'New — copy.\n', 'EM_DASH'),
    ('craftsmanship', 'source.py', BAD_FUNCTION, 'PARAM_COUNT'),
])
def test_direct_staged_reads_the_same_blob_as_the_hook(repo, case):
    checker, filename, bad, marker = case
    path = _stage(repo, filename, 'first\n', bad)
    path.write_text('Different local draft\n')
    for result in (_direct(repo, checker), run(repo)):
        assert result.returncode == 1, result.stdout + result.stderr
        assert marker in result.stdout
    assert path.read_text() == 'Different local draft\n'


@pytest.mark.parametrize('color', ['always', 'never'])
def test_two_line_replacement_started_at_line_two(repo, color):
    git(repo, 'config', 'color.diff', color)
    _stage(repo, 'docs/section.md', 'One\nTwo\nThree\n', 'One\nDeux\nLast — line.\n')
    for result in (_direct(repo, 'redaction'), run(repo)):
        assert result.returncode == 1, result.stdout + result.stderr
        assert result.stdout.count('EM_DASH') == 1


def test_deleting_a_paragraph_does_not_change_the_previous_sentence(repo):
    _stage(repo, 'README.md', 'Title\nOld — line.\nRemove me.\n', 'Title\nOld — line.\n')
    for result in (_direct(repo, 'redaction'), run(repo)):
        assert result.returncode == 0, result.stdout + result.stderr
        assert 'EM_DASH' not in result.stdout


def test_removing_code_fences_exposes_the_example_as_prose(repo):
    phrase = 'A — sentence.\nAnother example.\n'
    _stage(repo, 'README.md', 'Title\n```\n' + phrase + '```\n', 'Title\n' + phrase)
    for result in (_direct(repo, 'redaction'), run(repo)):
        assert result.returncode == 1, result.stdout + result.stderr
        assert 'EM_DASH' in result.stdout


def test_new_outer_block_changes_the_depth_of_existing_inner_lines(repo):
    body = 'if (one) {\nif (two) {\nif (three) {\nact();\n}\n}\n}\n'
    _stage(repo, 'source.js', body, 'function wrap() {\n' + body + '}\n')
    result = _direct(repo, 'craftsmanship')
    assert result.returncode == 1, result.stdout + result.stderr
    assert 'NESTING_TOO_DEEP' in result.stdout


def test_staged_text_without_text_hunks_is_measured_in_full(repo):
    (repo / '.gitattributes').write_text('*.py -diff\n')
    git(repo, 'add', '.gitattributes')
    _stage(repo, 'file.py', 'value = 1\n', BAD_FUNCTION)
    for result in (_direct(repo, 'craftsmanship'), run(repo)):
        assert result.returncode == 1, result.stdout + result.stderr
        assert 'PARAM_COUNT' in result.stdout


def test_copy_filename_delimiters_preserve_earlier_copy_as_unmodified(repo):
    _stage(repo, 'docs/section; 50%.md', 'Old — note.\nOne\n', 'Old — note.\nTwo\n')
    for result in (_direct(repo, 'redaction'), run(repo)):
        assert result.returncode == 0, result.stdout + result.stderr
        assert 'EM_DASH' not in result.stdout


@pytest.fixture
def checks():
    import importlib.util
    spec = importlib.util.spec_from_file_location('staged_checks', RUNNER)
    checks = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(checks)
    return checks


def test_an_index_edit_while_reading_ranges_requests_a_retry(repo, monkeypatch, checks):
    path = _stage(repo, 'README.md', 'First draft.\n', 'Second draft.\n')
    read_ranges = checks._ranges

    def stage_next_draft(*args):
        ranges = read_ranges(*args)
        path.write_text('Third draft.\n')
        git(repo, 'add', '--', 'README.md')
        return ranges

    monkeypatch.setattr(checks, '_ranges', stage_next_draft)
    with pytest.raises(ValueError, match='Index changed during snapshot'):
        checks.freeze(repo, checks.environment())


def test_inter_hunk_context_does_not_attribute_unchanged_copy(repo):
    git(repo, 'config', 'diff.interHunkContext', '8')
    before = 'Heading\nOld — line.\nSummary\n'
    after = 'New heading\nOld — line.\nNew summary\n'
    _stage(repo, 'README.md', before, after)
    for result in (_direct(repo, 'redaction'), run(repo)):
        assert result.returncode == 0, result.stdout + result.stderr
        assert 'EM_DASH' not in result.stdout


def test_range_reader_uses_one_private_index_even_during_a_new_edit(repo, monkeypatch, checks):
    path = _stage(repo, 'README.md', 'First\nSecond\n', 'First\nNew second\n')
    source = repo / '.git' / 'index'
    draft = source.read_bytes()
    active = []
    read = checks.git

    def observe(root, args, env):
        if '--cached' in args:
            private = Path(env['GIT_INDEX_FILE'])
            assert private != source and private.read_bytes() == draft
            active.append(private)
        return read(root, args, env)

    ranges = checks._ranges

    def stage_during_read(*args):
        path.write_text('New first\nSecond\n')
        git(repo, 'add', '--', 'README.md')
        try:
            return ranges(*args)
        finally:
            path.write_text('First\nNew second\n')
            git(repo, 'add', '--', 'README.md')

    monkeypatch.setattr(checks, 'git', observe)
    monkeypatch.setattr(checks, '_ranges', stage_during_read)
    env = checks.environment()
    _, scopes = checks.freeze(repo, env)
    assert set(scopes.values()) == {'README.md:2-2'}
    assert len(active) == 2 and active[0] == active[1]
    assert not active[0].exists() and 'GIT_INDEX_FILE' not in env


def test_alternate_index_is_used_only_for_the_source_repo(repo, monkeypatch, checks):
    path = _stage(repo, 'README.md', 'First\n', 'Second\n')
    original = (repo / '.git' / 'index').read_bytes()
    alternate = repo / 'alternate index'
    alternate.write_bytes(original)
    monkeypatch.chdir(repo)
    monkeypatch.setenv('GIT_INDEX_FILE', alternate.name)
    monkeypatch.setenv('ZETETIC_PROFILE', 'strict')
    path.write_text('Alternate — copy.\n', encoding='utf-8')
    git(repo, 'add', '--', 'README.md')
    path.write_text('Unstaged copy.\n')
    read = checks.git

    def observe(root, args, env):
        if root != repo or 'cat-file' in args:
            assert 'GIT_INDEX_FILE' not in env
        return read(root, args, env)

    monkeypatch.setattr(checks, 'git', observe)
    assert checks.check_staged(ROOT, repo) == 1
    assert (repo / '.git' / 'index').read_bytes() == original
    assert path.read_text() == 'Unstaged copy.\n'


def test_linked_worktree_uses_its_own_index(repo, tmp_path_factory):
    _stage(repo, 'README.md', 'First\n', 'Second\n')
    linked = tmp_path_factory.mktemp('worktrees') / 'linked'
    git(repo, 'worktree', 'add', '--detach', str(linked), 'HEAD')
    (linked / 'README.md').write_text('Worktree — copy.\n', encoding='utf-8')
    git(linked, 'add', '--', 'README.md')
    assert run(repo).returncode == 0
    assert run(linked).returncode == 1


def test_unmodified_tracked_name_does_not_block_unrelated_change(repo):
    filename = 'Icon\r'
    (repo / filename).write_text('Unused by staged checks.\n')
    git(repo, 'add', '--', filename)
    _stage(repo, 'README.md', 'First draft.\n', 'Second draft.\n')

    for result in (_direct(repo, 'craftsmanship'), _direct(repo, 'redaction'), run(repo)):
        assert result.returncode == 0, result.stdout + result.stderr


def test_changed_names_reject_control_bytes_but_keep_space_and_unicode(checks):
    good = 'docs/section é.md'
    assert checks._staged_names(os.fsencode(good) + b'\0') == [good]
    for delimiter in (b'\t', b'\n', b'\r', b'\x1f', b'\x7f'):
        with pytest.raises(checks.InvalidIndexPath, match='control character'):
            checks._staged_names(b'notes' + delimiter + b'backup.md\0')


def test_unsupported_staged_path_is_reported_as_blocking(checks, monkeypatch, capsys):
    def invalid_path(*args):
        raise checks.InvalidIndexPath('Index path contains a control character')

    monkeypatch.setattr(checks.sys, 'argv', [str(RUNNER), str(ROOT), str(ROOT)])
    monkeypatch.setattr(checks, 'check_staged', invalid_path)
    assert checks.main() == 1
    assert 'control character' in capsys.readouterr().err


@pytest.mark.parametrize(('span', 'start', 'end', 'status'), [
    ('8-12', '09', '10', 0),
    ('8-12', '6', '7', 1),
    ('8-', '8', '8', 0),
    ('8-12', '13', '11', 0),
    ('', '1', '1', 1),
    ('8-12', 'unknown', '10', 0),
    ('unknown-12', '1', '1', 0),
    ('8-12-20', '1', '1', 0),
    ('8', '1', '1', 0),
    ('8-12', '1', 'unknown', 0),
    ('8-12', '1000000000', '1000000000', 0),
    ('12-8', '1', '1', 0),
])
def test_span_attribution_requires_valid_decimal_bounds(span, start, end, status):
    env = dict(os.environ, ZETETIC_DIFF_RANGES=f'file.py:{span}')
    result = subprocess.run(
        ['bash', '-c', 'source "$1"; ds_touches file.py "$2" "$3"',
         'test-span', str(ROOT / 'tools/lib/diff-scope.sh'), start, end],
        env=env, capture_output=True, text=True,
    )
    assert result.returncode == status
    assert not result.stderr

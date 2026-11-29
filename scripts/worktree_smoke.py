#!/usr/bin/env python3
"""Offline worktree acceptance with real Git and a stateful Rex fake."""
import argparse
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--binary', default='target/debug/rexue')
    parser.add_argument('--output', type=pathlib.Path)
    args = parser.parse_args()
    binary = str(pathlib.Path(args.binary).resolve())
    real_git = shutil.which('git')
    assert real_git, 'Git is required for this acceptance script'
    checks = []
    with tempfile.TemporaryDirectory(prefix="rexue git ' spaces ") as tmp:
        root = pathlib.Path(tmp).resolve()
        repo = root / 'repository'
        repo.mkdir()
        env = {key: value for key, value in os.environ.items() if not key.startswith('GIT_')}
        env.update(XDG_CONFIG_HOME=str(root / 'xdg'), XDG_CACHE_HOME=str(root / 'cache'),
                   REXUE_STATE_DIR=str(root / 'state'), GIT_CONFIG_GLOBAL='/dev/null', GIT_CONFIG_NOSYSTEM='1')
        config = root / 'rexue.toml'
        config.write_text('strict_mode=true\n[[worktree]]\npath=' + json.dumps(str(repo)) + '\nicon="W"\n')

        def executable(path, source):
            path.write_text('#!' + sys.executable + '\n' + source)
            path.chmod(0o755)

        fake = root / 'fake rex'
        executable(fake, '''import json,pathlib,sys
root=pathlib.Path(__file__).parent
args=sys.argv[1:]
while args and args[0].startswith('-'):
 if args[0] in ('--timeout','-S'):args=args[2:]
 else:args=args[1:]
if args[:2]==['do','--eval']:
 print('Error: unknown flag: --eval',file=sys.stderr);sys.exit(2)
with (root/'rex-calls.jsonl').open('a') as f:f.write(json.dumps(args)+'\\n')
state=root/'rex-sessions.json'
sessions=json.loads(state.read_text()) if state.exists() else []
if args[:2]==['ls','--json']: print(json.dumps({'sessions':sessions}))
elif args[:2]==['whoami','--json']: print('{}')
elif args[:2]==['session','inspect']:
 s=next(s for s in sessions if s['session_id']==args[2]);print(json.dumps({'session':s,'windows':[]}))
elif args[0]=='new':
 counter=root/'next-session-id';number=int(counter.read_text())+1 if counter.exists() else 1;counter.write_text(str(number))
 s={'session_id':'session:'+str(number),'label':args[1],'path':args[args.index('-c')+1]};sessions.append(s);state.write_text(json.dumps(sessions));print(json.dumps({'session_id':s['session_id'],'initial_windows':[{'block_ids':['block:fixture']}]}))
elif args[0]=='kill':
 removed=pathlib.Path((root/'removed-path').read_text())
 assert not removed.exists(), 'Rex session closed before Git removed the checkout'
 state.write_text(json.dumps([s for s in sessions if s['session_id']!=args[1]]));print('{}')
else: print('{}')
''')
        base = [binary, '--rex-bin', str(fake), '--detach', '-C', str(config)]

        def run(command, cwd=repo, expected=0, local_env=env):
            result = subprocess.run(command, cwd=cwd, env=local_env, text=True, capture_output=True, timeout=45)
            assert (result.returncode == 0) == (expected == 0), (command, result.stdout, result.stderr)
            return result

        def cli(*args, **kwargs):
            return run([*base, *args], **kwargs)

        def git(*args, **kwargs):
            return run([real_git, *args], **kwargs).stdout.strip()

        def calls():
            return [json.loads(line) for line in (root / 'rex-calls.jsonl').read_text().splitlines()]

        def removal_row(result, path, branch):
            rows = json.loads(result.stdout)
            assert isinstance(rows, list) and len(rows) == 1, rows
            row = rows[0]
            assert (row['path'], row['branch']) == (str(path), branch), row
            assert isinstance(row['kind'], str) and row['kind'], row
            assert isinstance(row['branch_outcome'], str) and row['branch_outcome'], row
            return row

        git('init', '-b', 'main')
        git('config', 'user.name', 'Fixture')
        git('config', 'user.email', 'fixture@example.invalid')
        git('config', 'commit.gpgsign', 'false')
        (repo / 'tracked.txt').write_text('base\n')
        git('add', 'tracked.txt')
        git('commit', '-m', 'base')
        base_head = git('rev-parse', 'HEAD')
        (repo / 'tracked.txt').write_text('main\n')
        git('commit', '-am', 'main')
        main_head = git('rev-parse', 'HEAD')
        common_dir = pathlib.Path(git('rev-parse', '--path-format=absolute', '--git-common-dir'))
        exclude = common_dir / 'info/exclude'
        exclude.parent.mkdir(exist_ok=True)
        exclude.write_text('# fixture exclusion\n/local-only\n')
        hooks = root / 'git-hooks'
        hooks.mkdir()
        hook_log = root / 'checkout-hooks.jsonl'
        git('config', 'core.hooksPath', str(hooks))
        executable(hooks / 'post-checkout', f'''import json,pathlib,sys
with pathlib.Path({str(hook_log)!r}).open('a') as out:
 json.dump([str(pathlib.Path.cwd()), *sys.argv[1:]], out)
 out.write('\\n')
''')

        branch = 'feature/login'
        tree = repo / '.worktrees' / branch
        first = json.loads(cli('worktree', 'create', branch, '--path', str(repo), '--json').stdout)
        assert first['created'] and pathlib.Path(first['path']) == tree, first
        hook_calls = [json.loads(line) for line in hook_log.read_text().splitlines()]
        assert len(hook_calls) == 1 and hook_calls[0][0] == str(tree), hook_calls
        assert hook_calls[0][-2:] == [main_head, '1'], hook_calls
        assert git('rev-parse', 'HEAD', cwd=tree) == main_head
        assert not (root / 'rex-calls.jsonl').exists(), 'create must not call Rex'
        exclusions = exclude.read_text().splitlines()
        assert exclusions[:2] == ['# fixture exclusion', '/local-only'] and '/.worktrees/' in exclusions, exclusions
        assert git('check-ignore', '-v', '--', '.worktrees/').split('\t')[0].endswith(':/.worktrees/')
        assert git('status', '--porcelain') == ''
        checks.extend(['slash-branch-path', 'current-head-base', 'native-post-checkout-hook',
                       'create-without-rex', 'common-local-worktree-exclusion'])

        rows = json.loads(cli('worktree', 'list', '--json', '--path', str(tree)).stdout)
        assert {(r['branch'], r['path'], r['head']) for r in rows} == {
            ('main', str(repo), main_head), (branch, str(tree), main_head),
        }, rows
        assert all(r['repo'] == str(repo) and r['icon'] == 'W' for r in rows), rows
        checks.append('discover-from-linked-checkout-and-icons')
        connected = json.loads(cli('worktree', 'connect', branch, '--json').stdout)
        assert pathlib.Path(connected['path']) == tree and connected['created'], connected
        again = json.loads(cli('worktree', 'connect', '--path', str(tree), '--json').stdout)
        assert not again['created'] and again['session_id'] == connected['session_id'], again
        assert [json.loads(line) for line in hook_log.read_text().splitlines()] == hook_calls
        creation = next(call for call in calls() if call[0] == 'new')
        assert pathlib.Path(creation[creation.index('-c') + 1]) == tree
        checks.extend(['rex-actual-cwd', 'rex-session-reuse', 'no-checkout-hook-on-reuse'])
        global_rows = json.loads(cli('list', '--json').stdout)
        assert any(r['source'] == 'rex' and pathlib.Path(r['path']) == tree for r in global_rows)
        assert all(r['source'] == 'rex' for r in global_rows), global_rows
        checks.append('main-list-only-live-sessions')

        arbitrary = root / 'existing checkout'
        detached = root / 'detached checkout'
        git('worktree', 'add', '-b', 'existing', str(arbitrary), base_head)
        git('worktree', 'add', '--detach', str(detached), base_head)
        listed = {r['path']: r for r in json.loads(cli('worktree', 'list', '--json').stdout)}
        assert listed[str(arbitrary)]['branch'] == 'existing'
        assert listed[str(detached)]['branch'] is None and listed[str(detached)]['head'] == base_head
        for target, path in [('existing', arbitrary), (str(detached), detached)]:
            connection = json.loads(cli('worktree', 'connect', target, '--json').stdout)
            assert connection['created'] and connection['path'] == str(path), connection
        checks.extend(['arbitrary-registered-checkout-reuse', 'detached-checkout-list-and-connect'])

        # Make linked HEAD differ from main to distinguish the default and explicit bases.
        implicit_tree = repo / '.worktrees' / 'from-linked'
        implicit = json.loads(cli('worktree', 'create', 'from-linked', '--path', str(arbitrary), '--json').stdout)
        assert implicit['created'] and implicit['path'] == str(implicit_tree), implicit
        assert git('rev-parse', 'HEAD', cwd=implicit_tree) == base_head
        explicit_tree = repo / '.worktrees' / 'explicit-base'
        explicit = json.loads(cli('worktree', 'create', 'explicit-base', '--base', base_head, '--json').stdout)
        assert explicit['created'] and explicit['path'] == str(explicit_tree), explicit
        assert git('rev-parse', 'HEAD', cwd=explicit_tree) == base_head
        assert exclude.read_text().splitlines().count('/.worktrees/') == 1
        checks.extend(['default-base-from-linked-head', 'explicit-base', 'exclusion-idempotent'])

        # Intercept specific Git calls to exercise failures and a concurrent ref update.
        bin_dir = root / 'bin'
        bin_dir.mkdir()
        executable(bin_dir / 'git', f'''import os,pathlib,subprocess,sys
root=pathlib.Path(__file__).parent.parent
args=sys.argv[1:]
advance=root/'advance-before-delete'
if advance.exists() and (('update-ref' in args and '-d' in args) or ('branch' in args and '-D' in args)):
 ref,oid=advance.read_text().splitlines()
 advance.unlink()
 subprocess.run([{real_git!r},'update-ref',ref,oid],check=True)
if 'fetch' in args:
 (root/'fetch-attempted').touch()
if ('worktree','list') in zip(args,args[1:]) and (root/'list-fail').exists():
 print('fixture Git list failure',file=sys.stderr);sys.exit(7)
os.execv({real_git!r}, [{real_git!r}, *args])
''')
        observed_git = dict(env, PATH=str(bin_dir) + os.pathsep + env.get('PATH', os.defpath))
        git('branch', 'local-only', base_head)
        for remote in ['origin', 'backup']:
            git('remote', 'add', remote, str(root / (remote + '.git')))
            git('update-ref', f'refs/remotes/{remote}/ambiguous', base_head)
            git('update-ref', f'refs/remotes/{remote}/local-only', main_head)
        git('update-ref', 'refs/remotes/origin/remote-only', base_head)
        git('config', 'branch.autoSetupMerge', 'false')
        for target in ['local-only', 'remote-only']:
            connection = json.loads(cli('worktree', 'connect', target, '--json', local_env=observed_git).stdout)
            checkout = repo / '.worktrees' / target
            assert connection['created'] and connection['path'] == str(checkout), connection
            assert git('rev-parse', 'HEAD', cwd=checkout) == base_head
            assert git('symbolic-ref', '--short', 'HEAD', cwd=checkout) == target
        assert git('rev-parse', '--abbrev-ref', '--symbolic-full-name', '@{upstream}',
                   cwd=repo / '.worktrees/remote-only') == 'origin/remote-only'
        before = git('worktree', 'list', '--porcelain')
        before_calls = calls()
        before_refs = git('for-each-ref', '--format=%(refname) %(objectname)')
        for target in ['ambiguous', 'unknown']:
            failure = cli('worktree', 'connect', target, expected=1, local_env=observed_git)
            assert target in failure.stderr and failure.stderr.strip(), failure.stderr
            assert not (repo / '.worktrees' / target).exists()
        assert git('worktree', 'list', '--porcelain') == before
        assert git('for-each-ref', '--format=%(refname) %(objectname)') == before_refs
        assert not any(c[0] == 'new' for c in calls()[len(before_calls):])
        assert not (root / 'fetch-attempted').exists()
        checks.extend(['local-branch-precedes-remote-refs', 'unique-remote-tracking-branch',
                       'ambiguous-remote-ref-rejected', 'unknown-branch-rejected', 'connect-does-not-fetch'])
        (root / 'list-fail').touch()
        assert 'fixture Git list failure' in cli('worktree', 'list', expected=1, local_env=observed_git).stderr
        (root / 'list-fail').unlink()
        checks.append('git-subprocess-error-propagation')

        git('worktree', 'lock', '--reason', 'fixture lock', str(arbitrary))
        cli('worktree', 'remove', 'existing', '--force', '-D', expected=1)
        assert arbitrary.is_dir() and git('show-ref', '--verify', 'refs/heads/existing')
        cli('worktree', 'remove', 'main', '--path', str(tree), '--force', '-D', expected=1)
        assert repo.is_dir() and git('rev-parse', 'refs/heads/main') == main_head
        assert not any(call[0] == 'kill' for call in calls())
        checks.extend(['locked-worktree-protection', 'main-worktree-protection'])

        session_state = root / 'rex-sessions.json'
        sessions = json.loads(session_state.read_text())
        moved = next(s for s in sessions if s['session_id'] == connected['session_id'])
        moved['path'] = str(root)
        session_state.write_text(json.dumps(sessions))
        (root / 'removed-path').write_text(str(tree))
        (tree / 'untracked').write_text('unsaved')
        git('config', 'status.showUntrackedFiles', 'no')
        cli('worktree', 'remove', branch, expected=1)
        assert (tree / 'untracked').read_text() == 'unsaved'
        assert not any(call[0] == 'kill' for call in calls())
        git('config', '--unset', 'status.showUntrackedFiles')
        checks.append('preserve-untracked-files-even-when-git-status-hides-them')
        (tree / 'tracked.txt').write_text('staged\n')
        git('add', 'tracked.txt', cwd=tree)
        (tree / 'tracked.txt').write_text('unstaged\n')
        status = git('status', '--porcelain', cwd=tree)
        for flags in [[], ['-D']]:
            failure = cli('worktree', 'remove', branch, *flags, expected=1)
            assert any(word in failure.stderr.lower() for word in ('uncommitted', 'dirty', 'modified')), failure.stderr
            assert git('status', '--porcelain', cwd=tree) == status
            assert git('show', ':tracked.txt', cwd=tree) == 'staged'
            assert (tree / 'tracked.txt').read_text() == 'unstaged\n'
            assert (tree / 'untracked').read_text() == 'unsaved'
            assert git('rev-parse', 'refs/heads/' + branch) == main_head
            assert not any(call[0] == 'kill' for call in calls())
        forced = removal_row(cli('worktree', 'remove', str(tree), '--force', '--json'), tree, branch)
        assert not tree.exists() and git('rev-parse', 'refs/heads/' + branch) == main_head
        assert forced['branch_outcome'] == 'not_attempted', forced
        assert [call for call in calls() if call[0] == 'kill'] == [['kill', connected['session_id']]]
        assert connected['session_id'] not in {s['session_id'] for s in json.loads(session_state.read_text())}
        checks.extend(['dirty-checkout-protection-including-staged-changes', 'delete-branch-does-not-force-removal',
                       'force-removes-dirty-checkout-and-keeps-branch', 'close-recorded-rex-session-after-removal'])
        failure = cli('worktree', 'remove', branch, expected=1)
        assert 'not a registered worktree' in failure.stderr, failure.stderr
        recreated = json.loads(cli('worktree', 'connect', branch, '--name', 'recreated-login', '--json').stdout)
        assert recreated['created'] and recreated['session_id'] != connected['session_id'], recreated
        assert recreated['path'] == str(tree) and recreated['name'] == 'recreated-login', recreated
        checks.extend(['remove-requires-registered-checkout', 'reconnect-retained-local-branch-with-explicit-name'])

        removed = removal_row(cli('worktree', 'remove', 'explicit-base', '--json'), explicit_tree, 'explicit-base')
        assert removed['branch_outcome'] == 'not_attempted', removed
        assert not explicit_tree.exists() and git('rev-parse', 'refs/heads/explicit-base') == base_head
        git('commit', '--allow-empty', '-m', 'unmerged worktree commit', cwd=implicit_tree)
        deleted = removal_row(cli('worktree', 'remove', 'from-linked', '-D', '--json'), implicit_tree, 'from-linked')
        assert deleted['branch_outcome'] == 'deleted', deleted
        assert not implicit_tree.exists()
        git('show-ref', '--verify', '--quiet', 'refs/heads/from-linked', expected=1)
        checks.extend(['default-remove-keeps-branch-and-json-outcome', 'delete-unmerged-branch-without-force'])

        raced = 'concurrent-tip'
        raced_path = repo / '.worktrees' / raced
        cli('worktree', 'create', raced, '--base', base_head)
        git('config', 'branch.' + raced + '.description', 'keep this')
        (root / 'advance-before-delete').write_text('refs/heads/' + raced + '\n' + main_head)
        result = cli('worktree', 'remove', raced, '-D', '--json', expected=1, local_env=observed_git)
        assert removal_row(result, raced_path, raced)['branch_outcome'] == 'retained_raced'
        assert not raced_path.exists() and git('rev-parse', 'refs/heads/' + raced) == main_head
        assert git('config', 'branch.' + raced + '.description') == 'keep this'
        checks.append('branch-advanced-before-deletion-keeps-new-tip-and-config')

        rejected_branch = 'reject-delete'
        rejected_tree = root / 'deletion rejected checkout'
        git('worktree', 'add', '-b', rejected_branch, str(rejected_tree))
        connection = json.loads(cli('worktree', 'connect', rejected_branch, '--json').stdout)
        assert connection['created'] and connection['path'] == str(rejected_tree), connection
        hook_marker = root / 'branch-deletion-rejected'
        executable(hooks / 'reference-transaction', f'''import pathlib,sys
if sys.argv[1] == 'prepared':
 for line in sys.stdin:
  _, new_oid, ref = line.split()
  if ref == {'refs/heads/' + rejected_branch!r} and set(new_oid) == {{'0'}}:
   pathlib.Path({str(hook_marker)!r}).touch()
   print('fixture rejected branch deletion',file=sys.stderr)
   sys.exit(1)
''')
        (root / 'removed-path').write_text(str(rejected_tree))
        partial = removal_row(cli('worktree', 'remove', rejected_branch, '-D', '--json', expected=1),
                              rejected_tree, rejected_branch)
        assert partial['branch_outcome'] == 'retained_failed' and partial['error'], partial
        assert hook_marker.exists() and git('rev-parse', 'refs/heads/' + rejected_branch) == main_head
        assert not rejected_tree.exists() and str(rejected_tree) not in git('worktree', 'list', '--porcelain')
        assert [call for call in calls() if call[0] == 'kill'] == [
            ['kill', connected['session_id']], ['kill', connection['session_id']],
        ]
        assert connection['session_id'] not in {s['session_id'] for s in json.loads(session_state.read_text())}
        checks.append('rejected-branch-deletion-reports-partial-failure-and-closes-rex')

        # A terminal can enter a worktree while retaining the repository label.
        sessions = json.loads(session_state.read_text())
        retained = next(s for s in sessions if s['session_id'] == recreated['session_id'])
        retained['label'] = 'repository'
        session_state.write_text(json.dumps(sessions))
        main = json.loads(cli('worktree', 'connect', 'main', '--json').stdout)
        assert main['created'] and main['name'] == 'repository@main', main
        assert pathlib.Path(main['path']) == repo and main['session_id'] != retained['session_id']
        main_again = json.loads(cli('worktree', 'connect', 'main', '--json').stdout)
        assert not main_again['created'] and main_again['session_id'] == main['session_id'], main_again
        assert retained in json.loads(session_state.read_text())
        checks.append('worktree-switch-auto-name-collision-and-reuse')
        git_version = git('--version')
    receipt = json.dumps({'checks': checks, 'count': len(checks), 'git': git_version}, indent=2)
    if args.output:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(receipt + '\n')
    print(receipt)


if __name__ == '__main__':
    main()

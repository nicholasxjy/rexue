#!/usr/bin/env python3
"""Real system-fzf acceptance in a controlling PTY; isolated Rex and Git fixtures."""
import argparse
import errno
import fcntl
import json
import os
import pathlib
import pty
import re
import select
import shlex
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time

MARKER = b'REXUE_TTY_REPORT='


def child():
    initial = termios.tcgetattr(0)
    proc = subprocess.Popen(sys.argv[2:])
    signal.signal(signal.SIGTERM, lambda *_: proc.send_signal(signal.SIGTERM))
    code = proc.wait()
    current = termios.tcgetattr(0)
    # PENDIN is kernel state (retype pending input), not terminal configuration.
    # macOS can set it on canonical-mode restoration; the next read clears it.
    # Compare every other bit, speed and control character exactly.
    pending = getattr(termios, 'PENDIN', 0)
    initial[3] &= ~pending
    current[3] &= ~pending
    os.write(1, MARKER + json.dumps({'restored': current == initial, 'exit': code}).encode() + b'\n')
    return code


class Session:
    def __init__(self, binary, cfg, root, arguments=None, env_extra=None, cwd=None, width=120):
        self.master, self.slave = pty.openpty()
        fcntl.ioctl(self.slave, termios.TIOCSWINSZ, struct.pack('HHHH', 30, width, 0, 0))
        env = dict(os.environ, TERM='xterm-256color', TERM_PROGRAM='rexue-pty-test', REXUE_STATE_DIR=str(root / 'state'), XDG_CACHE_HOME=str(root / 'cache'))
        # Non-color defaults must be ignored; otherwise they corrupt the row protocol.
        env.update(FZF_DEFAULT_OPTS='--multi --print-query --bind enter:abort', FZF_DEFAULT_OPTS_FILE='', FZF_DEFAULT_COMMAND='exit 93')
        env.update(env_extra or {})
        args = arguments if arguments is not None else ['--detach', '-C', str(cfg), 'picker']
        def setup():
            os.setsid()
            fcntl.ioctl(0, termios.TIOCSCTTY, 0)
        self.proc = subprocess.Popen([sys.executable, __file__, '--child', binary, *args], cwd=cwd or root, env=env,
                                     stdin=self.slave, stdout=self.slave, stderr=self.slave, preexec_fn=setup)
        self.capture = bytearray()

    def drain(self, timeout=0.05):
        ready, _, _ = select.select([self.master], [], [], timeout)
        if ready:
            try:
                self.capture.extend(os.read(self.master, 65536))
            except OSError as error:
                if error.errno != errno.EIO:
                    raise

    def until(self, predicate, message, timeout=8):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            self.drain()
            if predicate():
                return
        terminal = '\n'.join(re.sub(r' {10,}', ' ', line.strip()) for line in self.text().splitlines() if line.strip())
        raise AssertionError(message + '\n' + terminal[-2500:])

    def text(self, offset=0):
        # fzf uses cursor movements, so this is an output transcript, not a grid.
        # Assertions about filtering use preview/selection effects, never absence
        # of a name in this transcript (which contains earlier frames).
        return re.sub(r'\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07]*(?:\x07|\x1b\\))', '', self.capture[offset:].decode('utf-8', 'replace'))

    def expect(self, text, timeout=8):
        self.until(lambda: text in self.text(), 'missing fzf output: ' + text, timeout)

    def send(self, data):
        os.write(self.master, data)

    def resize(self, width, height):
        fcntl.ioctl(self.slave, termios.TIOCSWINSZ, struct.pack('HHHH', height, width, 0, 0))
        os.killpg(self.proc.pid, signal.SIGWINCH)

    def finish(self, expected=0):
        self.until(lambda: MARKER in self.capture, 'terminal restoration report missing')
        self.proc.wait(timeout=2)
        report = json.loads(re.search(MARKER + rb'([^\r\n]+)', self.capture)[1])
        assert report == {'restored': True, 'exit': expected}, (report, self.text()[-2500:])
        assert self.proc.returncode == expected
        return report

    def close(self):
        if self.proc.poll() is None:
            os.killpg(self.proc.pid, signal.SIGKILL)
        os.close(self.master)
        os.close(self.slave)
        self.proc.wait(timeout=2)


def executable(path, text):
    path.write_text(text)
    path.chmod(0o755)


def assert_terminal_palette(capture):
    for sequence in re.findall(rb'\x1b\[([0-9;]*)m', capture):
        params = [int(value or 0) for value in sequence.split(b';')]
        index = 0
        while index < len(params):
            value = params[index]
            if value in (38, 48, 58):
                assert params[index + 1] == 5, ('fixed RGB color', sequence)
                assert params[index + 2] < 16, ('fixed 256-color theme', sequence)
                index += 3
            else:
                index += 1


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--binary', default='target/debug/rexue')
    parser.add_argument('--output', type=pathlib.Path)
    args = parser.parse_args()
    binary = str(pathlib.Path(args.binary).resolve())
    checks = []
    with tempfile.TemporaryDirectory(prefix="rexue fzf ' ") as directory:
        root = pathlib.Path(directory)
        cfg = root / 'config.toml'
        bin_dir = root / 'bin'
        bin_dir.mkdir()
        rex = bin_dir / 'rex-fixture'
        name = "项目 same '; $(touch INJECTED) {q}"
        fixture_path = root / 'fixture.json'
        fixture = {'name': name, 'path': str(root)}
        fixture_path.write_text(json.dumps(fixture))
        (root/'rex-calls.jsonl').touch()
        executable(rex, '#!' + sys.executable + '\n' + '''import json,pathlib,sys
root=pathlib.Path(__file__).parent.parent
fixture=json.loads((root/'fixture.json').read_text())
labels=json.loads((root/'labels.json').read_text()) if (root/'labels.json').exists() else {}
a=sys.argv[4:]
if a[:1]==['-S']:a=a[2:]
if a[:2]==['do','--eval']:
    print('Error: unknown flag: --eval',file=sys.stderr);sys.exit(2)
with (root/'rex-calls.jsonl').open('a') as f:f.write(json.dumps(a)+'\\n')
if (root/'agents-mode').exists():
    if a[:2]==['ls','--json']:
        print(json.dumps({'sessions':[{'session_id':'session:agents','label':'agent-project'}]}));sys.exit(0)
    if a[:2]==['session','inspect']:
        windows=[]
        for window,blocks in [('shell',['shell']),('agents',['first','second'])]:
            windows.append({'window_id':'window:'+window+'-00000000','label':'Agents' if window=='agents' else 'Window 00000000','focused_block_id':'block:'+blocks[0],
                            'layers':[{'blocks':[{'block_id':'block:'+b,'creator_name':'com.superlogical.terminal'} for b in blocks]}]})
        if (root/'floating-mode').exists():
            windows[1]['layers'].append({'kind':'floating','blocks':[{'block_id':'block:picker','creator_name':'com.superlogical.terminal'}]})
            windows[1]['focused_block_id']='block:picker'
        print(json.dumps({'active_window_id':'window:shell-00000000','windows':windows}));sys.exit(0)
    if a[:2]==['block','call']:
        block=a[5]
        pid=2 if block=='block:first' else 3
        if a[6]=='title':
            print(json.dumps({'title':{'block:shell':'Shell |  | title','block:first':'Agent title','block:second':'Other pane title'}.get(block,'TemporaryOverlayCanary')}))
        elif a[6]=='process':
            print(json.dumps({'last_exit':None,'foreground':{'pid':pid,'name':'node' if block not in ['block:shell','block:picker'] else 'zsh','argv0':'pi' if block not in ['block:shell','block:picker'] else 'zsh','cwd':fixture['path']}}))
        else:
            states=json.loads((root/'agent-states.json').read_text()) if (root/'agent-states.json').exists() else {}
            print(json.dumps({'records':[{'app':'pi','state':states.get(block,'working' if block=='block:first' else 'blocked'),'owner':{'pid':pid,'name':'node'}}] if block not in ['block:shell','block:picker'] else []}))
        sys.exit(0)
    if a[0]=='capture':print('AGENT_PREVIEW_'+a[4]);sys.exit(0)
    if a[0]=='focus':print('{}');sys.exit(0)
if a[:2]==['whoami','--json']:
    killed=(root/'killed').read_text().splitlines() if (root/'killed').exists() else []
    default='session:agents' if (root/'agents-mode').exists() else next((i for i in ['session:first','session:second'] if i not in killed),'')
    current=(root/'current-session').read_text() if (root/'current-session').exists() else default
    print((root/'current-context.json').read_text() if (root/'current-context.json').exists() else json.dumps({'session_id':current}))
elif a[:2]==['ls','--json']:
    killed=(root/'killed').read_text().splitlines() if (root/'killed').exists() else []
    print(json.dumps({'sessions':[{'session_id':'session:'+i,'label':labels.get('session:'+i,fixture['name'])} for i in ['first','second'] if 'session:'+i not in killed]}))
elif a[:2]==['session','inspect']:
    window={'window_id':'window:fixture','label':fixture.get('tabs',{}).get(a[2],'Terminal'),'focused_block_id':'block:fixture'}
    if a[2] in fixture.get('panes',{}):
        window['layers']=[{'blocks':[{'block_id':'block:fixture','label':fixture['panes'][a[2]]}]}]
    print(json.dumps({'session_id':a[2],'label':labels.get(a[2],fixture['name']),'active_window_id':'window:fixture','windows':[window]}))
elif a[:2]==['session','rename']:
    if (root/'rename-fail').exists():print('rename fixture failure',file=sys.stderr);sys.exit(7)
    labels[a[2]]=a[3]
    (root/'labels.json').write_text(json.dumps(labels))
    print('{}')
elif a[:2]==['block','call']:print(json.dumps({'foreground':{'cwd':fixture.get('paths',{}).get(a[3],fixture['path'])}}))
elif a[0]=='capture':print('PREVIEW_'+a[2])
elif a[0]=='focus':print('{}')
elif a[0]=='new':print(json.dumps({'session_id':'session:new','initial_windows':[{'block_ids':['block:fixture']}]}))
elif a[0]=='kill':
    with (root/'killed').open('a') as f:f.write(a[1]+'\\n')
    print('{}')
elif a[:2]==['client','ls']:print('{"clients":[]}')
else:
    print('unexpected fixture command: '+repr(a),file=sys.stderr);sys.exit(91)
''')
        config = 'strict_mode=true\n[tui]\nshow_tabs=true\npreview=true\npreview_min_width=50\n[[session]]\nname=' + json.dumps(name, ensure_ascii=False) + '\npath=' + json.dumps(str(root)) + '\nalias="Ä"\nalias_auto_connect=true\n'
        expanded_config = config.replace('[tui]\n', '[tui]\nexpand_all_on_start=true\n', 1)
        cfg.write_text(config)
        base = ['--rex-bin', str(rex), '--detach', '-C', str(cfg)]

        def run_case(label, arguments, interact, expected=0, env_extra=None, color_check=assert_terminal_palette):
            print("PTY: " + label, flush=True)
            s = Session(binary, cfg, root, arguments=[*base, *arguments], env_extra=env_extra, width=160)
            try:
                interact(s)
                report = s.finish(expected)
                color_check(s.capture)
                checks.append({'case': label, **report})
                return s.text()
            finally:
                s.close()

        ctrl_alt_h, ctrl_alt_l = b'\x1b[104;7u', b'\x1b[108;7u'
        up, down = b'\x1b[A', b'\x1b[B'

        def send_expect(s, data, expected):
            offset = len(s.capture)
            s.send(data)
            s.until(lambda: expected in s.text(offset), 'missing output after key: ' + expected)

        alder, birch = root/'.pi', root/'Projects'/'BirchProject'
        alder.mkdir()
        birch.mkdir(parents=True)
        fixture_path.write_text(json.dumps({**fixture,
            'paths': {'session:first': str(alder), 'session:second': str(birch)},
            'tabs': {'session:first': 'AlderConsole', 'session:second': 'BirchBeacon'},
            'panes': {'session:first': 'AlderShell', 'session:second': 'BirchShell'},
        }))
        grouped_labels = root/'labels.json'
        grouped_labels.write_text(json.dumps({'session:first': 'AlderSession', 'session:second': 'BirchSession'}))
        current_session = root/'current-session'
        current_session.write_text('session:first')

        def project_navigation(s):
            s.expect('8/8')
            s.expect('PREVIEW_session:first')
            s.expect('>  └── ▾ AlderSession')
            s.expect('Ctrl-Alt-L expand · Ctrl-Alt-H collapse')
            for project, session, tab, pane in [
                ('~/.pi', 'AlderSession', 'AlderConsole', 'AlderShell'),
                ('~/Projects/BirchProject', 'BirchSession', 'BirchBeacon', 'BirchShell'),
            ]:
                for branch in (project, session, tab):
                    s.expect('▾ ' + branch)
                s.expect('└── ' + pane)
            send_expect(s, ctrl_alt_h, '>  └── ▸ AlderSession')
            # Plain Ctrl+L and the previous Shift shortcut leave the session folded.
            s.send(b'\x0c\x1b[108;6u')
            send_expect(s, ctrl_alt_h, '>  ▾ ~/.pi')
            send_expect(s, b'\r', '>  ▸ ~/.pi')
            send_expect(s, b'\r', '└── ▸ AlderSession')
            send_expect(s, b'\x1b[104;6u' + ctrl_alt_l, '>  └── ▸ AlderSession')
            send_expect(s, ctrl_alt_l, '>  └── ▾ AlderSession')
            # xterm and legacy reports must navigate the same tree as CSI-u.
            send_expect(s, b'\x1b[27;7;104~', '>  └── ▸ AlderSession')
            send_expect(s, b'\x1b\x08', '>  ▾ ~/.pi')
            send_expect(s, b'\x1b[27;7;108~', '>  └── ▸ AlderSession')
            send_expect(s, b'\x1b\x0c', '>  └── ▾ AlderSession')
            send_expect(s, ctrl_alt_l, '>      └── ▾ AlderConsole')
            s.send(b'\r')

        tree_arguments = ['picker', '--icons=false']
        tree_env = {'HOME': str(root.resolve()), 'REXUE_STATE_DIR': str(root/'tree-state')}
        cfg.write_text(expanded_config)
        before = len((root/'rex-calls.jsonl').read_text().splitlines())
        text = run_case('project-tree-fold-enter-and-connect-tab', tree_arguments, project_navigation, env_extra=tree_env)
        assert re.search(r'session:first\r?\nREXUE_TTY_REPORT=', text), text[-2000:]
        calls = [json.loads(line) for line in (root/'rex-calls.jsonl').read_text().splitlines()[before:]]
        assert ['focus', '-s', 'session:first', 'window:fixture'] in calls, calls

        def search_folded_project(s):
            s.expect('>  └── ▾ AlderSession')
            send_expect(s, up, '>  ▾ ~/.pi')
            send_expect(s, down * 4, '>  ▾ ~/Projects/BirchProject')
            send_expect(s, ctrl_alt_h, '>  ▸ ~/Projects/BirchProject')
            offset = len(s.capture)
            # Plain Ctrl+H edits the query even when the selected row is a branch.
            send_expect(s, b'BirchShelx', '0/0')
            send_expect(s, b'\x08l', 'PREVIEW_session:second')
            searched = s.text(offset)
            for row in ['BirchProject', 'BirchSession', 'BirchBeacon', 'BirchShell']:
                assert row in searched, searched
            offset = len(s.capture)
            send_expect(s, b'\x7f' * len('BirchShell'), '5/5')
            s.until(lambda: '▸ ~/Projects/BirchProject' in s.text(offset) and '▾ ~/.pi' in s.text(offset),
                    'clearing search did not restore the explicit fold')
            send_expect(s, b'~/Projects/BirchProject', '1/1')
            send_expect(s, b'\r', 'BirchSession')
            send_expect(s, b'\r', '1/1')
            s.send(b'\x1b')

        run_case('search-folded-pane-with-ancestors-and-project-only-enter', tree_arguments, search_folded_project, env_extra=tree_env)

        def start_fully_folded(s):
            s.expect('2/2')
            s.expect('▸ ~/.pi')
            s.expect('>  ▸ ~/Projects/BirchProject')
            send_expect(s, b'\r', '└── ▸ BirchSession')
            send_expect(s, ctrl_alt_l, '>  └── ▸ BirchSession')
            send_expect(s, ctrl_alt_l, '└── ▸ BirchBeacon')
            send_expect(s, ctrl_alt_l, '>      └── ▸ BirchBeacon')
            send_expect(s, ctrl_alt_l, '└── BirchShell')
            send_expect(s, up * 3, '>  ▸ ~/.pi')
            send_expect(s, b'\r', '└── ▸ AlderSession')
            send_expect(s, ctrl_alt_l, '>  └── ▸ AlderSession')
            send_expect(s, ctrl_alt_l, '└── ▸ AlderConsole')
            send_expect(s, ctrl_alt_l, '>      └── ▸ AlderConsole')
            send_expect(s, ctrl_alt_l, '└── AlderShell')
            s.send(b'\x1b')

        folded_config = config.replace('[tui]\n', '[tui]\nexpand_all_on_start=false\n', 1)
        cfg.write_text(folded_config)
        current_session.write_text('session:second')
        run_case('project-tree-starts-all-branches-folded', tree_arguments, start_fully_folded, env_extra=tree_env)
        text = run_case('search-folded-tab-accepts-first-real-match', [*tree_arguments, '--query=BirchBeacon'],
                        lambda s: (s.expect('BirchProject'), s.expect('BirchSession'), s.expect('PREVIEW_session:second'), s.send(b'\r')),
                        env_extra=tree_env)
        assert re.search(r'session:second\r?\nREXUE_TTY_REPORT=', text), text[-2000:]
        cfg.write_text(config.replace('show_tabs=true', 'show_tabs=false', 1))
        run_case('project-tree-hides-tab-rows-when-disabled', [*tree_arguments, '--query=^BirchBeacon$'],
                 lambda s: (s.expect('0/0'), s.send(b'\x1b')), env_extra=tree_env)
        cfg.write_text(config)
        current_session.unlink()
        grouped_labels.unlink()
        fixture_path.write_text(json.dumps(fixture))

        theme = 'fg+:#123456,bg+:#234567,pointer:#345678,prompt:#456789'
        rgb_codes = [b'38;2;18;52;86', b'48;2;35;69;103', b'38;2;52;86;120', b'38;2;69;103;137']

        def assert_custom_theme(capture):
            for code in rgb_codes:
                assert code in capture, ('missing custom fzf color', code)

        def themed_dialog(s, key, heading):
            s.expect('PREVIEW_session:first')
            s.until(lambda: all(code in s.capture for code in rgb_codes), 'picker did not inherit fzf colors')
            start = len(s.capture)
            s.send(key)
            s.expect(heading)
            s.until(lambda: all(code in s.capture[start:] for code in rgb_codes), 'dialog did not inherit fzf colors')
            assert_custom_theme(s.capture[start:])
            send_expect(s, b'\x1b', 'Enter connect')
            s.send(b'\x1b')

        opts_file = root/'fzf theme.opts'
        opts_file.write_text("# Personal fzf theme\n--color '" + theme + "'\n--multi --bind 'enter:abort'\n")
        for label, defaults in [
            ('environment', {'FZF_DEFAULT_OPTS': '--color="' + theme + '" --multi --bind enter:abort'}),
            ('file', {'FZF_DEFAULT_OPTS_FILE': str(opts_file)}),
            ('environment-overrides-file', {'FZF_DEFAULT_OPTS_FILE': str(opts_file), 'FZF_DEFAULT_OPTS': '--color=fg+:#123456,bg+:#234567'}),
        ]:
            if label == 'environment-overrides-file':
                opts_file.write_text('--color="fg+:#abcdef,bg+:#fedcba,pointer:#345678,prompt:#456789"\n')
            for dialog, key, heading in [('rename', b'\x12', 'New name > '), ('remove', b'\x18', 'Confirm > ')]:
                run_case('fzf-custom-colors-' + label + '-' + dialog, ['picker', '--rex'],
                         lambda s: themed_dialog(s, key, heading),
                         env_extra={'NO_COLOR': '', **defaults}, color_check=assert_custom_theme)

        def assert_no_color(capture):
            for sequence in re.findall(rb'\x1b\[([0-9;]*)m', capture):
                params = [int(value or 0) for value in sequence.split(b';')]
                assert not any(30 <= value <= 49 or 90 <= value <= 107 for value in params), ('unexpected fzf color', sequence)

        for label, defaults in [('no-color-env', {'NO_COLOR': '1'}), ('no-color-option', {'FZF_DEFAULT_OPTS': '--no-color'})]:
            run_case('fzf-' + label, ['picker', '--rex'], lambda s: (s.expect(name), s.send(b'\x1b')),
                     env_extra=defaults, color_check=assert_no_color)

        (root/'current-session').write_text('session:second')
        text = run_case('initial-focus-current-session-full-id-with-duplicate-names', ['picker', '--rex'],
                        lambda s: (s.expect('PREVIEW_session:second'), s.send(b'\r')))
        assert re.search(r'session:second\r?\nREXUE_TTY_REPORT=', text), text[-2000:]
        (root/'labels.json').write_text(json.dumps({'session:first': 'first unique', 'session:second': 'second unique'}))
        def current_session_search(s):
            s.expect('PREVIEW_session:second')
            send_expect(s, b'first unique', 'PREVIEW_session:first')
            offset = len(s.text())
            send_expect(s, b'\x7f' * len('first unique'), 'second unique')
            assert 'first unique' in s.text()[offset:], s.text()[offset:]
            s.send(b'\x1b')
        run_case('session-search-restores-visible-project', ['picker', '--rex'], current_session_search)
        (root/'labels.json').unlink()
        text = run_case('prefilled-query-keeps-first-search-result', ['picker', '--rex', '--query=same'],
                        lambda s: (s.expect('PREVIEW_session:first'), s.send(b'\r')))
        assert re.search(r'session:first\r?\nREXUE_TTY_REPORT=', text), text[-2000:]
        (root/'current-session').write_text('session:missing')
        run_case('missing-current-session-can-navigate-open-project', ['picker', '--rex'],
                 lambda s: (s.expect('5/5'), send_expect(s, ctrl_alt_l, 'PREVIEW_session:first'), s.send(b'\x1b')))
        (root/'current-session').unlink()

        (root/'agents-mode').touch()
        context = root/'current-context.json'
        current = {'session_id': 'session:agents', 'window_id': 'window:agents-00000000', 'block_id': 'block:second'}
        context.write_text(json.dumps(current))
        before = len((root/'rex-calls.jsonl').read_text().splitlines())
        run_case('initial-focus-current-pane-in-agent-picker', ['picker', '--agents'],
                 lambda s: (s.expect('AGENT_PREVIEW_block:second'), s.send(b'\r')))
        calls = [json.loads(line) for line in (root/'rex-calls.jsonl').read_text().splitlines()[before:]]
        assert ['focus', '-s', 'session:agents', 'block:second'] in calls, calls
        cfg.write_text(expanded_config)
        before = len((root/'rex-calls.jsonl').read_text().splitlines())
        def current_session_with_pane_marker(s):
            s.expect('7/7')
            s.expect('AGENT_PREVIEW_block:shell')
            s.expect('>  └── ▾ [Ä] agent-project')
            s.expect('Other pane title  [Blocked]  ')
            s.send(b'\r')
        run_case('initial-focus-session-with-current-agent-pane', ['picker', '--rex', '--icons=false'],
                 current_session_with_pane_marker)
        calls = [json.loads(line) for line in (root/'rex-calls.jsonl').read_text().splitlines()[before:]]
        assert not any(call[0] == 'focus' for call in calls), calls
        def assert_current_marker_color(capture):
            assert_terminal_palette(capture)
            styles = re.findall(rb'\x1b\[([0-9;]*)m' + ''.encode(), capture)
            assert styles, 'current-pane marker has no explicit color'
            for style in styles:
                params = [int(value or 0) for value in style.split(b';')]
                assert 1 in params and 32 in params, ('current-pane marker is not bold green', style)

        def current_pane_marker(s):
            title = 'Other pane title  [Blocked]'
            def expect_marker(offset=0):
                row = title + '  '
                s.until(lambda: row in s.text()[offset:], 'current-pane marker does not follow the title with spacing')
            expect_marker()
            offset = len(s.text())
            s.send(b'\x0f')
            expect_marker(offset)
            offset = len(s.text())
            s.resize(80, 30)
            expect_marker(offset)
            offset = len(s.text())
            s.send(b'\x1b[A')
            expect_marker(offset)
            s.send(b'\x1b')
        run_case('current-pane-marker-follows-preview-and-resize',
                 ['picker', '--agents', '--icons=false', '--no-preview'], current_pane_marker,
                 env_extra={'NO_COLOR': ''}, color_check=assert_current_marker_color)
        run_case('current-pane-marker-with-prefilled-query',
                 ['picker', '--agents', '--icons=false', '--no-preview', '--query=Other pane title'],
                 lambda s: (s.expect(''), s.send(b'\x1b')),
                 env_extra={'NO_COLOR': ''}, color_check=assert_current_marker_color)
        for label, defaults in [('no-color-env', {'NO_COLOR': '1'}), ('no-color-option', {'NO_COLOR': '', 'FZF_DEFAULT_OPTS': '--no-color'})]:
            run_case('current-pane-marker-' + label,
                     ['picker', '--agents', '--icons=false', '--no-preview', '--query=Other pane title'],
                     lambda s: (s.expect(''), s.send(b'\x1b')),
                     env_extra=defaults, color_check=assert_no_color)
        current['block_id'] = 'block:missing'
        context.write_text(json.dumps(current))
        before = len((root/'rex-calls.jsonl').read_text().splitlines())
        run_case('missing-pane-still-allows-tab-selection', ['picker', '--rex', '--query=^Agents · Agent title · Other pane title$'],
                 lambda s: (s.expect('AGENT_PREVIEW_block:first'), s.send(b'\r')))
        calls = [json.loads(line) for line in (root/'rex-calls.jsonl').read_text().splitlines()[before:]]
        assert ['focus', '-s', 'session:agents', 'window:agents-00000000'] in calls, calls
        current['window_id'] = 'window:missing'
        context.write_text(json.dumps(current))
        before = len((root/'rex-calls.jsonl').read_text().splitlines())
        run_case('initial-focus-missing-tab-falls-back-to-session', ['picker', '--rex'],
                 lambda s: (s.expect('AGENT_PREVIEW_block:shell'), s.send(b'\r')))
        calls = [json.loads(line) for line in (root/'rex-calls.jsonl').read_text().splitlines()[before:]]
        assert not any(call[0] == 'focus' for call in calls), calls
        current.update(window_id='window:shell-00000000', block_id='block:shell')
        context.write_text(json.dumps(current))
        before = len((root/'rex-calls.jsonl').read_text().splitlines())
        run_case('initial-focus-shortcut-origin-pane', ['picker', '--agents', '--focus-pane=block:second'],
                 lambda s: (s.expect('AGENT_PREVIEW_block:second'), s.send(b'\r')))
        calls = [json.loads(line) for line in (root/'rex-calls.jsonl').read_text().splitlines()[before:]]
        assert ['focus', '-s', 'session:agents', 'block:second'] in calls, calls
        current.update(window_id='window:agents-00000000', block_id='block:second')
        context.write_text(json.dumps(current))
        run_case('initial-focus-pane-does-not-override-prefilled-query', ['picker', '--agents', '--query=working'],
                 lambda s: (s.expect('AGENT_PREVIEW_block:first'), s.send(b'\x1b')))
        def pane_search(s):
            s.expect('AGENT_PREVIEW_block:second')
            s.send(b'working')
            s.expect('1/1')
            s.expect('AGENT_PREVIEW_block:first')
            send_expect(s, b'\x7f' * len('working'), '2/2')
            s.send(b'\x1b')
        run_case('initial-focus-pane-applies-once', ['picker', '--agents'], pane_search)
        (root/'floating-mode').touch()
        current.update(block_id='block:picker')
        context.write_text(json.dumps(current))
        before = len((root/'rex-calls.jsonl').read_text().splitlines())
        run_case('initial-focus-legacy-floating-picker-selects-session', ['picker', '--rex'],
                 lambda s: (s.expect('AGENT_PREVIEW_block:shell'), s.send(b'\r')))
        calls = [json.loads(line) for line in (root/'rex-calls.jsonl').read_text().splitlines()[before:]]
        assert not any(call[0] == 'focus' for call in calls), calls
        run_case('floating-picker-excludes-self-with-prefilled-query', ['picker', '--rex', "--query='TemporaryOverlayCanary"],
                 lambda s: (s.expect('0/0'), s.send(b'\x1b')))
        def reopened_floating_picker(s):
            s.expect('7/7')
            s.expect('AGENT_PREVIEW_block:shell')
            send_expect(s, down * 3, 'AGENT_PREVIEW_block:picker')
            send_expect(s, ctrl_alt_h, '5/5')
            send_expect(s, ctrl_alt_l, '7/7')
            send_expect(s, down * 2, 'AGENT_PREVIEW_block:second')
            s.send(b'\x1b')

        for index in range(2):
            run_case('floating-picker-reopen-excludes-self-' + str(index + 1),
                     ['picker', '--rex', '--focus-pane=block:second'], reopened_floating_picker)
        (root/'floating-mode').unlink()
        context.unlink()

        def agent_navigation(s):
            s.resize(240, 30)
            s.expect('7/7')
            s.expect('AGENT_PREVIEW_block:shell')
            s.expect('├── ▾   Shell title')
            s.expect('└── ▾   Agents · Agent title · Other pane title')
            s.expect('Other pane title  [Blocked]')
            send_expect(s, down * 3, 'AGENT_PREVIEW_block:first')
            send_expect(s, ctrl_alt_l + down, 'AGENT_PREVIEW_block:second')
            s.send(b'\r')
        run_case('agents-after-session-group-inactive-tab-duplicate-names-exact-pane', ['picker', '--agents', '--rex'], agent_navigation)
        calls=[json.loads(line) for line in (root/'rex-calls.jsonl').read_text().splitlines()]
        assert ['focus','-s','session:agents','block:second'] in calls,calls

        run_case('tree-select-tab-with-current-format', ['picker', '--rex', '--query=^Agents · Agent title · Other pane title$'],
                 lambda s: (s.expect('AGENT_PREVIEW_block:first'), s.send(b'\r')))
        run_case('tree-select-ordinary-pane', ['picker', '--rex', '--query=pane 1 · Shell'],
                 lambda s: (s.expect('AGENT_PREVIEW_block:shell'), s.send(b'\r')))
        calls=[json.loads(line) for line in (root/'rex-calls.jsonl').read_text().splitlines()]
        assert ['focus','-s','session:agents','window:agents-00000000'] in calls,calls
        assert ['focus','-s','session:agents','block:shell'] in calls,calls

        before = len((root/'rex-calls.jsonl').read_text().splitlines())
        run_case('tree-select-ordinary-pane-without-query', ['picker', '--rex', '--icons=false'],
                 lambda s: (s.expect('>  └── ▾ [Ä] agent-project'),
                            send_expect(s, down * 2, '>      │   └── Shell title'), s.send(b'\r')))
        calls = [json.loads(line) for line in (root/'rex-calls.jsonl').read_text().splitlines()[before:]]
        assert ['focus', '-s', 'session:agents', 'block:shell'] in calls, calls

        def toggle_agents(s, key=b'@', total=2):
            s.expect(f'{total}/{total}')
            s.expect('AGENT_PREVIEW_block:shell')
            s.send(key)
            s.expect('2/2')
            s.expect('Working')
            s.expect('AGENT_PREVIEW_block:first')
            s.send(b'Shell')
            s.expect('0/0')
            offset = len(s.capture)
            s.send(key)
            s.until(lambda: b'AGENT_PREVIEW_block:shell' in s.capture[offset:], 'toggle did not restore shell with search intact')
            offset = len(s.capture)
            s.send(key)
            s.until(lambda: b'0/0' in s.capture[offset:], 'toggle discarded search instead of filtering agents')
            send_expect(s, b'\x7f' * len('Shell'), '2/2')
            offset = len(s.capture)
            # Paste the full query so partial matches cannot satisfy the preview check.
            s.send(b'\x1b[200~Other pane title\x1b[201~')
            s.until(lambda: '1/1' in s.text(offset) and 'AGENT_PREVIEW_block:second' in s.text(offset),
                    'agent query did not settle on the second pane')
            s.send(b'\r')

        before = len((root/'rex-calls.jsonl').read_text().splitlines())
        run_case('toggle-agents-from-session-tab-pane-tree', ['picker'], lambda s: toggle_agents(s, total=7))
        calls = [json.loads(line) for line in (root/'rex-calls.jsonl').read_text().splitlines()[before:]]
        assert ['focus', '-s', 'session:agents', 'block:second'] in calls, calls

        states = root/'agent-states.json'
        states.write_text(json.dumps({'block:first': 'done', 'block:second': 'working'}))
        def grouped_agents(s, icons=True):
            s.expect('7/7')
            s.expect('AGENT_PREVIEW_block:shell')
            offset = len(s.capture)
            s.send(b'@')
            s.expect('2/2')
            s.expect('  Working' if icons else 'Working')
            s.expect('  Done' if icons else 'Done')
            icon = '󰚩  ' if icons else ''
            s.expect('└── ' + icon + 'Other pane title  [•••]')
            s.expect('└── ' + icon + 'Agent title  [Done]')
            if not icons:
                assert all(glyph not in s.text(offset) for glyph in ('', '', '󰚩')), s.text(offset)
            s.expect('AGENT_PREVIEW_block:second')
            # Double-click the first status heading; it must leave the picker open.
            click = b'\x1b[<0;5;4M\x1b[<0;5;4m'
            s.send(click * 2)
            query = b"'Other pane title"
            s.send(query)
            s.expect('1/1')
            offset = len(s.capture)
            s.send(b'\x7f' * len(query))
            s.until(lambda: b'2/2' in s.capture[offset:], 'heading double-click exited the picker')
            for key, target, message in [
                (b'\x1b[B', b'AGENT_PREVIEW_block:first', 'Down did not skip the next heading'),
                (b'\x1b[A', b'AGENT_PREVIEW_block:second', 'Up did not skip the previous heading'),
                (b'\x04', b'AGENT_PREVIEW_block:first', 'Half-page down did not select an agent'),
                (b'\x15', b'AGENT_PREVIEW_block:second', 'Half-page up did not select an agent'),
            ]:
                offset = len(s.capture)
                s.send(key)
                s.until(lambda: target in s.capture[offset:], message)
            s.send(b'#')
            s.expect('#1')
            s.expect('#2')
            s.send(b'2')
        for icons in [True, False]:
            before = len((root/'rex-calls.jsonl').read_text().splitlines())
            run_case('toggle-agents-status-tree-navigation-numbering-icons-' + str(icons),
                     ['picker', '--icons=' + str(icons).lower()], lambda s: grouped_agents(s, icons))
            calls = [json.loads(line) for line in (root/'rex-calls.jsonl').read_text().splitlines()[before:]]
            assert ['focus', '-s', 'session:agents', 'block:first'] in calls, calls
        states.unlink()

        cfg.write_text(config.replace('show_tabs=true\n', '', 1))
        run_case('toggle-agents-from-default-pane-tree', ['picker'], toggle_agents)
        cfg.write_text(config.replace('show_tabs=true\n', '', 1) + '\n[tui.keybindings]\ntoggle_agents=["alt-a"]\n')
        run_case('toggle-agents-custom-binding', ['picker'], lambda s: toggle_agents(s, key=b'\x1ba'))
        cfg.write_text(config.replace('show_tabs=true\n', '', 1) + '\n[tui.keybindings]\ntoggle_agents=[]\n')
        run_case('toggle-agents-disabled-restores-literal-at-input', ['picker'],
                 lambda s: (s.expect('2/2'), s.send(b'@'), s.expect('0/0'), s.send(b'\x1b')))
        cfg.write_text(config.replace('show_tabs=true\n', '', 1))
        def panes_without_tabs(s):
            s.resize(240, 30)
            s.expect('2/2')
            s.expect('>  └── ▸ [Ä] agent-project')
            s.expect('AGENT_PREVIEW_block:shell')
            send_expect(s, ctrl_alt_l, '5/5')
            s.expect('├── Shell title')
            s.expect('├── Agent title  [•••]')
            s.expect('└── Other pane title  [Blocked]')
            send_expect(s, ctrl_alt_h, '2/2')
            send_expect(s, ctrl_alt_l, '5/5')
            send_expect(s, down * 3, 'AGENT_PREVIEW_block:second')
            s.send(b'\r')
        before = len((root/'rex-calls.jsonl').read_text().splitlines())
        run_case('default-hidden-tabs-flatten-panes-across-tabs', ['picker', '--rex', '--agents', '--icons=false'], panes_without_tabs)
        calls = [json.loads(line) for line in (root/'rex-calls.jsonl').read_text().splitlines()[before:]]
        assert ['focus', '-s', 'session:agents', 'block:second'] in calls, calls
        run_case('hidden-tabs-search-and-select-pane', ['picker', '--rex', '--query=blocked'],
                 lambda s: (s.expect('AGENT_PREVIEW_block:second'), s.send(b'\r')))
        run_case('hidden-tabs-keep-agent-only-list-flat', ['picker', '--agents'],
                 lambda s: (s.expect('2/2'), s.expect('AGENT_PREVIEW_block:first'), s.send(b'\x1b')))
        cfg.write_text(config)

        def agent_guards(s):
            s.expect('AGENT_PREVIEW_block:first')
            s.send(b'\x18')
            s.expect('Agent rows cannot be removed')
            s.send(b'\x12')
            s.expect('Only live Rex sessions can be renamed')
            s.send(b'\x1b')
        run_case('agents-reject-session-delete-and-rename-actions', ['picker', '--agents'], agent_guards)
        run_case('agents-filter-by-state-and-connect-pane', ['picker', '--agents'],
                 lambda s: (s.expect('AGENT_PREVIEW_block:first'), s.send(b'blocked'), s.expect('1/1'), s.expect('AGENT_PREVIEW_block:second'), s.send(b'\r')))
        def pane_title_search(s, tree):
            s.expect('Other pane title  [Blocked]')
            if tree:
                s.expect('Agents · Agent title · Other pane title')
                s.expect('AGENT_PREVIEW_block:first')
                s.send(down)
            s.expect('AGENT_PREVIEW_block:second')
            s.send(b'\r')
        for flags in [['--rex'], ['--agents']]:
            run_case('pane-own-title-search-' + flags[0], ['picker', *flags, '--icons=false', '--query=Other pane title'],
                     lambda s: pane_title_search(s, flags == ['--rex']))
            calls=[json.loads(line) for line in (root/'rex-calls.jsonl').read_text().splitlines()]
            assert ['focus','-s','session:agents','block:second'] in calls,calls
        assert not (root/'killed').exists()
        (root/'agents-mode').unlink()

        cfg.write_text(config + '\n[[session]]\nname="not running"\npath=' + json.dumps(str(root/'not-running')) + '\nalias="absent"\n')
        def session_navigation(s):
            s.expect('5/5')
            s.expect('PREVIEW_session:first')
            send_expect(s, down * 2, 'PREVIEW_session:second')
            s.send(b'\r')
        text = run_case('default-list-excludes-unconnected-configured-targets', ['picker'], session_navigation)
        assert 'session:second' in text
        cfg.write_text(config)

        def no_agents(s):
            s.expect('5/5')
            s.send(b'@')
            s.expect('0/0')
            send_expect(s, b'@', '5/5')
            s.send(b'\x1b')
        run_case('toggle-agents-empty-results-and-restore', ['picker'], no_agents)

        def cancel(s):
            s.expect(name)
            s.expect('PREVIEW_session:first')
            s.resize(42, 12)
            s.send(b'zzzero-no-matches')
            s.expect('zzzero-no-matches')
            s.expect('0/0')
            s.send(b'\x1b')
        run_case('session-cancel-filter-preview-resize', ['picker', '--rex'], cancel)
        run_case('session-sigterm-restores-terminal', ['picker', '--rex'],
                 lambda s: (s.expect(name), s.proc.send_signal(signal.SIGTERM)))
        run_case('preview-cli-hidden-then-toggle', ['picker', '--rex', '--no-preview'],
                 lambda s: (s.expect(name), s.send(b'\x0f'), s.expect('PREVIEW_session:first'), s.send(b'\x1b')))
        assert not (root / 'killed').exists()
        for spelling in [[], ['pick'], ['pk']]:
            text = run_case('entry-' + ('default' if not spelling else spelling[0]), spelling,
                            lambda s: (s.expect(name), s.send(b'\x1b')))

        text = run_case('duplicate-name-select-second-id', ['picker', '--rex'],
                        lambda s: (s.expect('PREVIEW_session:first'), send_expect(s, down * 2, 'PREVIEW_session:second'), s.send(b'\r')))
        assert 'session:second' in text
        text = run_case('unicode-alias-auto-connect', ['picker', '--rex'],
                        lambda s: (s.expect(name), s.send('/ä'.encode())))
        assert 'session:first' in text
        text = run_case('prefilled-alias-does-not-auto-connect', ['picker', '--rex', '--query=/ä'],
                        lambda s: (s.expect(name), s.expect('PREVIEW_session:first'), s.send(b'\x1b')))
        assert not text.rstrip().endswith('session:first')
        text = run_case('disable-alias-auto-and-select', ['picker', '--rex', '--no-alias-auto'],
                        lambda s: (s.expect('PREVIEW_session:first'), send_expect(s, '/ä'.encode(), '1/1'), s.send(b'\r')))
        assert 'session:first' in text
        text = run_case('index-shortcut-second-id', ['picker', '--rex'],
                        lambda s: (s.expect('PREVIEW_session:first'), s.send(b'#'), s.expect('#3'), s.send(b'3')))
        assert 'session:second' in text

        custom_keys = '''
[tui.keybindings]
accept = ['alt-a', 'alt-s']
cancel = ['alt-q', 'alt-z']
up = ['alt-k', 'alt-p']
down = ['alt-j', 'alt-n']
toggle_preview = ['alt-o', 'alt-v']
rename = ['alt-r', 'f2']
remove = ['alt-x', 'alt-d']
select_3 = ['alt-2', 'alt-3']
confirm_yes = ['alt-y', 'alt-v']
confirm_no = ['alt-n', 'alt-c']
'''
        cfg.write_text(config + custom_keys)

        def custom_navigation(s):
            s.resize(320, 30)
            s.expect('Alt-A connect')
            s.expect('Alt-R rename')
            s.expect('PREVIEW_session:first')
            for down, up in [(b'\x1bj', b'\x1bk'), (b'\x1bn', b'\x1bp')]:
                send_expect(s, down * 2, 'PREVIEW_session:second')
                send_expect(s, up * 2, 'PREVIEW_session:first')
            s.send(b'\x1bz')
        run_case('configured-multiple-navigation-keys-and-header', ['picker', '--rex'], custom_navigation)
        for key in [b'\x1ba', b'\x1bs']:
            text = run_case('configured-accept-' + key.hex(), ['picker', '--rex'], lambda s, key=key: (s.expect('PREVIEW_session:first'), s.send(key)))
            assert 'session:first' in text
        for key in [b'\x1b2', b'\x1b3']:
            text = run_case('configured-index-' + key.hex(), ['picker', '--rex', '--query=#'], lambda s, key=key: (s.expect('#3'), s.send(key)))
            assert 'session:second' in text
        for key in [b'\x1bo', b'\x1bv']:
            run_case('configured-preview-' + key.hex(), ['picker', '--rex', '--no-preview'], lambda s, key=key: (s.expect('Alt-O preview'), s.send(key), s.expect('PREVIEW_session:first'), s.send(b'\x1bq')))
        for key in [b'\x1br', b'\x1bOQ']:
            def configured_rename(s, key=key):
                s.expect('PREVIEW_session:first')
                send_expect(s, key, 'New name >')
                s.expect('Alt-A save')
                send_expect(s, b'\x1ba', 'Alt-A connect')
                s.send(b'\x1bq')
            run_case('configured-rename-and-input-accept-' + key.hex(), ['picker', '--rex'], configured_rename)
        for key, no in [(b'\x1bx', b'\x1bn'), (b'\x1bd', b'\x1bc')]:
            def configured_decline(s, key=key, no=no):
                s.expect('PREVIEW_session:first')
                send_expect(s, key, 'Kill this Rex session?')
                send_expect(s, no, 'Alt-A connect')
                s.send(b'\x1bq')
            run_case('configured-remove-and-decline-' + key.hex(), ['picker', '--rex'], configured_decline)
        for yes in [b'\x1by', b'\x1bv']:
            def configured_confirm(s, yes=yes):
                s.expect('PREVIEW_session:first')
                send_expect(s, b'\x1bx', 'Kill this Rex session?')
                s.send(yes)
                s.until(lambda: (root/'killed').exists(), 'configured confirmation did not remove the session')
                s.expect('Alt-A connect')
                s.send(b'\x1bq')
            run_case('configured-confirm-yes-' + yes.hex(), ['picker', '--rex'], configured_confirm)
            assert (root/'killed').read_text() == 'session:first\n'
            (root/'killed').unlink()

        run_case('overridden-default-keys-no-longer-trigger-actions', ['picker', '--rex'],
                 lambda s: (s.expect('PREVIEW_session:first'), s.send(b'\x12\x18\r\x1b\x1bz')))
        assert not (root/'killed').exists()
        cfg.write_text(config + '\n[tui.keybindings]\nrename=[]\ntoggle_preview=[]\nselect_2=[]\n')
        def disabled_shortcuts(s):
            s.expect('PREVIEW_session:first')
            s.send(b'\x12\x0f')
            send_expect(s, b'#2', '#2')
            s.send(b'\x1b')
        run_case('empty-key-arrays-disable-actions-and-restore-digit-input', ['picker', '--rex'], disabled_shortcuts)
        cfg.write_text(config)

        def rename_calls():
            return [call for call in (json.loads(line) for line in (root/'rex-calls.jsonl').read_text().splitlines()) if call[:2] == ['session', 'rename']]

        def resume_after(s, data):
            start = len(s.capture)
            s.send(data)
            s.until(lambda: b'Enter connect' in s.capture[start:], 'picker did not resume after rename')

        def open_rename(s):
            s.expect('PREVIEW_session:first')
            s.send(b'\x12')
            s.expect('Rename Rex session')
            s.expect('New name > ')

        def cancel_rename(s):
            open_rename(s)
            s.send(b'\x15cancelled rename')
            resume_after(s, b'\x1b')
            s.send(b'\x1b')
        run_case('rename-cancel-preserves-name', ['picker', '--rex'], cancel_rename)
        run_case('rename-unchanged-is-noop', ['picker', '--rex'],
                 lambda s: (open_rename(s), resume_after(s, b'\r'), s.send(b'\x1b')))
        assert not rename_calls()

        def empty_rename(s):
            open_rename(s)
            s.send(b'\x15   \r')
            s.expect('session name cannot be empty')
            s.send(b'\x1b')
        run_case('rename-empty-name-rejected', ['picker', '--rex'], empty_rename)
        def reject_tab_rename(s):
            s.expect('PREVIEW_session:first')
            send_expect(s, down, '└──   Terminal')
            s.send(b'\x12')
            s.expect('Only live Rex sessions can be renamed')
            s.send(b'\x1b')
        run_case('rename-tab-row-rejected', ['picker', '--rex'], reject_tab_rename)
        assert not rename_calls()

        (root/'rename-fail').touch()
        def failed_rename(s):
            # The fixture executable has a long path; show its complete error beside the preview.
            s.resize(600, 30)
            open_rename(s)
            s.send(b'\x15failed name\r')
            s.expect('Rename failed:')
            s.expect('rename fixture failure')
            s.send(b'\x1b')
        run_case('rename-backend-error-retains-list', ['picker', '--rex'], failed_rename)
        (root/'rename-fail').unlink()
        assert not (root/'labels.json').exists()

        renamed = "项目 renamed '; $(touch RENAME_INJECTED) {q}"
        before_calls = len((root/'rex-calls.jsonl').read_text().splitlines())
        def rename_second(s):
            s.resize(240, 30)
            s.expect('PREVIEW_session:first')
            s.send(down)
            s.expect('PREVIEW_session:second')
            s.send(b'\x12')
            s.expect('Rename Rex session')
            s.send(b'\x15' + renamed.encode())
            resume_after(s, b'\r')
            s.expect('2/2')  # The original query still shows the first session and its project.
            start = len(s.capture)
            s.send(b'\x7f' * len('same'))
            s.until(lambda: renamed in s.capture[start:].decode('utf-8', 'replace'), 'renamed row missing after clearing query')
            s.send(b'\x1b')
        text = run_case('rename-second-duplicate-refreshes-and-keeps-query', ['picker', '--rex', '--query=same'], rename_second)
        assert json.loads((root/'labels.json').read_text()) == {'session:second': renamed}
        calls = [json.loads(line) for line in (root/'rex-calls.jsonl').read_text().splitlines()[before_calls:]]
        assert [call for call in calls if call[:2] == ['session', 'rename']] == [['session', 'rename', 'session:second', renamed]]
        assert not any(call[0] in ['new', 'focus', 'kill'] or call[:2] == ['client', 'ls'] for call in calls)
        assert not (root/'RENAME_INJECTED').exists()
        (root/'labels.json').unlink()

        def decline(s):
            s.expect('PREVIEW_session:first')
            s.send(b'\x18')
            s.expect('Kill this Rex session?')
            s.send(b'n')
            # Wait for a second finder, instead of racing an Esc against teardown.
            start = len(s.capture)
            s.until(lambda: 'Enter connect' in s.capture[start:].decode('utf-8', 'replace'), 'picker did not resume')
            s.send(b'\x1b')
        run_case('remove-decline', ['picker', '--rex'], decline)
        assert not (root / 'killed').exists()
        def delete(s):
            s.expect('PREVIEW_session:first')
            s.send(b'\x18')
            s.expect('Kill this Rex session?')
            s.send(b'y')
            s.until(lambda: (root/'killed').exists(), 'remove callback was not called')
            s.expect('PREVIEW_session:second')
            s.send(b'\x1b')
        run_case('remove-confirm-and-refresh', ['picker', '--rex', '--query=same'], delete)
        assert (root / 'killed').read_text() == 'session:first\n'
        assert not (root / 'INJECTED').exists()
        def delete_last_and_query_alias(s):
            s.expect('PREVIEW_session:second')
            s.send(b'\x18')
            s.expect('Kill this Rex session?')
            s.send(b'y')
            s.until(lambda: (root/'killed').read_text().splitlines() == ['session:first', 'session:second'], 'last duplicate was not removed')
            s.expect('0/0')
            s.send(b'\x7f' * len('same') + '/ä'.encode())
            s.expect('/ä')
            deadline = time.monotonic() + 0.5
            s.until(lambda: time.monotonic() >= deadline or s.proc.poll() is not None, 'alias cancellation check timed out', timeout=2)
            assert s.proc.poll() is None, 'deleted alias auto-connected to a removed session'
            s.send(b'\x1b')
        run_case('last-duplicate-removal-retires-alias', ['picker', '--rex', '--query=same'], delete_last_and_query_alias)
        # Restore only the private fake session for the following worktree case.
        (root/'killed').write_text('session:first\n')

        repo = root / 'repo'
        repo.mkdir()
        env = {'GIT_CONFIG_NOSYSTEM': '1', 'GIT_CONFIG_GLOBAL': os.devnull, 'LC_ALL': 'C'}

        def git(*args, cwd=repo):
            return subprocess.run(['git', '-C', str(cwd), *args], env={**os.environ, **env},
                                  capture_output=True, check=True, timeout=10)

        git('init', '-b', 'main')
        (repo/'seed').write_text('fixture\n')
        git('add', 'seed')
        git('-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid', 'commit', '-m', 'fixture')
        tree = root/'custom checkout'
        git('worktree', 'add', '-b', 'feature/scoped', str(tree))
        cfg.write_text(config + '\n[[worktree]]\npath=' + json.dumps(str(repo)) + '\n')
        worktree_config = cfg.read_text()
        cfg.write_text(worktree_config + '\n[default_session]\npreview_command="printf CHECKOUT_PREVIEW_; git -C {} branch --show-current"\n')
        nested = repo/'nested'; nested.mkdir()
        linked = root/'repo link'; linked.symlink_to(nested, target_is_directory=True)
        for label, path_args, cwd, branch in [
            ('explicit-path', ['--path', str(repo)], root, 'main'),
            ('cwd-subdirectory', [], nested, 'main'),
            ('symlink-subdirectory', ['--path', str(linked)], root, 'main'),
            ('prefilled-query', ['--path', str(repo), '--query=feature/scoped'], root, 'feature/scoped'),
        ]:
            s = Session(binary, cfg, root, arguments=[*base, 'worktree', 'picker', *path_args], env_extra=env, cwd=cwd)
            try:
                s.expect('CHECKOUT_PREVIEW_' + branch)
                s.send(b'\x1b')
                report = s.finish()
                assert_terminal_palette(s.capture)
                checks.append({'case': 'initial-focus-worktree-' + label, **report})
            finally:
                s.close()
        cfg.write_text(worktree_config)
        empty_hint = 'Not a Git repository or no worktrees found'
        before_empty = (root/'rex-calls.jsonl').read_bytes()
        for path_args in [[], ['--path', str(root)]]:
            s = Session(binary, cfg, root, arguments=[*base, 'worktree', 'picker', *path_args], env_extra=env)
            try:
                s.expect(empty_hint)
                s.expect('0/0')
                s.send(b'\x12')
                s.expect('Refresh failed:')
                s.send(b'\x1b')
                checks.append({'case': 'worktree-non-repository-' + ('explicit-path' if path_args else 'cwd'), **s.finish()})
            finally:
                s.close()
        for case, branch in [('unborn', None), ('branch-without-checkout', 'remote-only')]:
            empty_repo = root/('bare-' + case)
            git('init', '--bare', '-b', branch or 'main', str(empty_repo))
            if branch:
                git('push', str(empty_repo), 'HEAD:refs/heads/' + branch)
            # Refresh the same path while alternating its repository contents.
            picker_repo = root/'refresh repo'
            picker_repo.symlink_to(empty_repo, target_is_directory=True)
            s = Session(binary, cfg, root, arguments=[*base, 'worktree', 'picker', '--path', str(picker_repo)], env_extra=env)
            try:
                s.expect(empty_hint)
                s.expect('0/0')
                picker_repo.unlink()
                picker_repo.symlink_to(repo, target_is_directory=True)
                offset = len(s.capture)
                s.send(b'\x12')
                s.until(lambda: b'feature/scoped' in s.capture[offset:], 'worktree refresh did not recover rows')
                s.expect('2/2')
                picker_repo.unlink()
                picker_repo.symlink_to(empty_repo, target_is_directory=True)
                offset = len(s.capture)
                s.send(b'\x12')
                s.until(lambda: empty_hint.encode() in s.capture[offset:], 'empty refresh did not show repository hint')
                s.until(lambda: b'0/0' in s.capture[offset:], 'empty refresh retained selectable rows')
                s.send(b'\x1b')
                checks.append({'case': 'worktree-empty-list-refresh-recovers-' + case, **s.finish()})
            finally:
                s.close()
                picker_repo.unlink(missing_ok=True)
        assert (root/'rex-calls.jsonl').read_bytes() == before_empty
        saved_git = root/'repo.git'
        s = Session(binary, cfg, root, arguments=[*base, 'wt', 'pk', '--path', str(repo)], env_extra=env)
        try:
            s.expect('feature/scoped')
            s.send(b'custom checkout')
            s.expect('custom checkout')
            s.expect('1/1')
            (repo/'.git').rename(saved_git)
            s.send(b'\x12')
            s.expect('Refresh failed:')
            s.send(b'zzzero-worktree')
            s.expect('zzzero-worktree')
            s.send(b'\x1b')
            checks.append({'case': 'worktree-generic-branch-path-refresh-error-filter-cancel', **s.finish()})
        finally:
            s.close()
            if saved_git.exists():
                saved_git.rename(repo/'.git')
        trap = root/'alias-trap'; trap.mkdir()
        cfg.write_text(cfg.read_text()+'\n[[session]]\nname="alias-trap"\npath='+json.dumps(str(trap))+'\nalias='+json.dumps(str(tree))+'\n')
        (root/'fixture.json').write_text(json.dumps({'name': name, 'path': str(tree)}))
        s = Session(binary, cfg, root, arguments=[*base, 'worktree', 'picker', '--path', str(repo), '--query=feature/scoped', '--refresh'], env_extra=env)
        try:
            s.expect('feature/scoped')
            s.send(b'\r')
            report = s.finish()
            assert 'session:second' in s.text(), s.text()[-2000:]
            checks.append({'case': 'worktree-selected-path-connects-without-alias-hijack', **report})
        finally:
            s.close()
        (root/'fixture.json').write_text(json.dumps({'name': name, 'path': str(repo)}))

        main_worktree_env = {**env, 'REXUE_STATE_DIR': str(root/'main-worktree-state')}

        def default_tab_tree(s, icons):
            s.resize(240, 30)
            s.expect('5/5')
            s.expect('AGENT_PREVIEW_block:shell')
            tab_icon = '  ' if icons else ''
            s.expect('├── ▸ ' + tab_icon + 'Shell title')
            s.expect('└── ▸ ' + tab_icon + 'Agents · Agent title · Other pane title')
            s.expect('feature/scoped  (worktree)')
            if icons:
                # One Rex shell and two agent panes, in discovery order before the checkout label.
                s.expect('agent-project  󰚩 󰚩  main')
            else:
                s.expect('agent-project  main')
                assert all(icon not in s.text() for icon in ('', '', '󰚩', '')), s.text()
            offset = len(s.capture)
            s.send(ctrl_alt_l)
            s.until(lambda: re.search(r'> +[│ ]*├── ▸ ' + re.escape(tab_icon + 'Shell title'), s.text(offset)),
                    'expand did not move from the session to its first tab')
            send_expect(s, ctrl_alt_l, '6/6')
            s.expect('└── ' + tab_icon + 'Shell title')
            send_expect(s, ctrl_alt_h, '5/5')
            s.send(b'\x1b')

        (root/'agents-mode').touch()
        for icons in [True, False]:
            run_case('default-project-tree-with-folded-panes-icons-' + str(icons),
                     ['picker', '--icons=' + str(icons).lower()], lambda s: default_tab_tree(s, icons),
                     env_extra=main_worktree_env)
        (root/'agents-mode').unlink()

        before_calls = len((root/'rex-calls.jsonl').read_text().splitlines())
        main_worktree_args = ['picker', "--query='feature/scoped"]
        selected_worktree = '>  └──   feature/scoped'

        def reject_removal_then_open(s):
            s.expect(selected_worktree)
            offset = len(s.capture)
            send_expect(s, b'\x18', 'Remove a checkout from the worktree picker')
            s.until(lambda: selected_worktree in s.text(offset), 'checkout lost focus after removal was refused')
            assert tree.is_dir()
            s.send(b'\r')

        text = run_case('main-picker-retains-and-opens-worktree-after-refusing-removal',
                        main_worktree_args, reject_removal_then_open, env_extra=main_worktree_env)
        assert re.search(r'session:new\r?\nREXUE_TTY_REPORT=', text), text[-2000:]
        calls = [json.loads(line) for line in (root/'rex-calls.jsonl').read_text().splitlines()[before_calls:]]
        created = [call for call in calls if call[0] == 'new']
        assert len(created) == 1 and not any(call[0] == 'kill' for call in calls), calls
        assert pathlib.Path(created[0][created[0].index('-c')+1]).resolve() == tree.resolve(), created
        (root/'fixture.json').write_text(json.dumps({'name': name, 'path': str(tree)}))
        saved_worktree_config = cfg.read_text()
        cfg.write_text(saved_worktree_config + '''
[tui.keybindings]
create_worktree = ['alt-w', 'alt-b']
refresh = ['alt-r', 'alt-f']
accept = ['alt-a', 'alt-s']
cancel = ['alt-q', 'alt-z']
''')
        for create, refresh_key, cancel_key in [(b'\x1bw', b'\x1br', b'\x1bq'), (b'\x1bb', b'\x1bf', b'\x1bz')]:
            s = Session(binary, cfg, root, arguments=[*base, 'wt', 'pk', '--path', str(repo), '--query=zz-no-current'], env_extra=env)
            try:
                s.expect('0/0')
                send_expect(s, refresh_key, 'Alt-W create')
                send_expect(s, create, 'Branch >')
                s.expect('Alt-A create and connect')
                send_expect(s, cancel_key, 'Alt-W create')
                s.expect('zz-no-current')
                s.send(cancel_key)
                checks.append({'case': 'configured-worktree-create-refresh-empty-results-' + create.hex(), **s.finish()})
            finally:
                s.close()
        cfg.write_text(saved_worktree_config)

        def open_branch_prompt(session):
            offset = len(session.capture)
            session.send(b'\x17')
            session.until(lambda: b'Branch >' in session.capture[offset:], 'Ctrl-W branch prompt missing')
        def created_calls():
            return [json.loads(line) for line in (root/'rex-calls.jsonl').read_text().splitlines() if json.loads(line)[0]=='new']
        before_create = len(created_calls())
        s = Session(binary, cfg, root, arguments=[*base, 'wt', 'pk', '--path', str(repo), '--query=zz-no-current'], env_extra=env)
        try:
            s.expect('0/0'); open_branch_prompt(s)
            s.send(b'feature/canceled')
            offset = len(s.capture); s.send(b'\x1b')
            s.until(lambda: b'Enter connect' in s.capture[offset:], 'picker did not reopen after canceling create')
            s.expect('zz-no-current'); s.send(b'\x1b')
            checks.append({'case':'worktree-create-cancel-from-empty-results',**s.finish()})
            assert len(created_calls()) == before_create
            assert not git('for-each-ref', '--format=%(refname)', 'refs/heads/feature/canceled').stdout
        finally:
            s.close()
        s = Session(binary, cfg, root, arguments=[*base, 'wt', 'pk', '--path', str(repo)], env_extra=env)
        try:
            s.expect('feature/scoped'); open_branch_prompt(s); s.send(b'\r')
            s.expect('Branch name must not be empty')
            open_branch_prompt(s); s.send(b'main\r')
            s.expect('Create failed:'); s.send(b'\x1b')
            checks.append({'case':'worktree-create-empty-and-existing-branch-errors-recover',**s.finish()})
            assert len(created_calls()) == before_create
        finally:
            s.close()
        s = Session(binary, cfg, root, arguments=[*base, 'wt', 'pk', '--path', str(repo), '--query=zz-no-current'], env_extra=env)
        try:
            s.expect('0/0'); open_branch_prompt(s)
            s.send(b'feature/picker-created\r')
            report = s.finish()
            assert 'session:new' in s.text(),s.text()[-2000:]
            new_tree=repo/'.worktrees/feature/picker-created'
            assert (new_tree/'.git').is_file()
            worktrees = git('worktree', 'list', '--porcelain', '-z').stdout.split(b'\0')
            assert b'worktree ' + os.fsencode(new_tree.resolve()) in worktrees, worktrees
            branch = git('symbolic-ref', '--short', 'HEAD', cwd=new_tree).stdout.strip()
            assert branch == b'feature/picker-created'
            calls=created_calls()[before_create:]
            assert len(calls)==1,calls
            assert pathlib.Path(calls[0][calls[0].index('-c')+1]).resolve()==new_tree.resolve(),calls
            # Keep the original case name for existing acceptance receipts.
            checks.append({'case':'worktree-create-from-empty-results-configured-path-hooks-once-and-connect',**report})
        finally:
            s.close()
        # Use a detached launcher so removal refreshes this picker without a session handoff.
        (root/'current-context.json').write_text('{}')
        # Exact matching keeps random checkout paths from matching the removed branch.
        s = Session(binary, cfg, root, arguments=[*base, 'wt', 'pk', '--path', str(repo), "--query='feature/scoped"], env_extra=env, width=320)
        try:
            s.expect('feature/scoped'); s.send(b'\x18')
            s.expect('Remove this worktree? This also closes all associated Rex sessions, tabs, panes and agents.')
            canceled_at = len(s.capture)
            s.send(b'n')
            s.until(lambda: b'Enter connect' in s.capture[canceled_at:], 'worktree picker did not reopen after cancel')
            assert tree.is_dir()

            dirty = tree/'untracked'
            dirty.touch()
            send_expect(s, b'\x18', 'Confirm >')
            s.send(b'y')
            s.expect('Remove failed:')
            s.expect('contains modified or untracked files')
            assert dirty.is_file()
            assert (root/'killed').read_text() == 'session:first\n'
            dirty.unlink()

            send_expect(s, b'\x18', 'Confirm >')
            s.send(b'y')
            s.until(lambda: not tree.exists(), 'worktree confirmation did not remove checkout')
            s.expect('0/0'); s.send(b'\x1b')
            checks.append({'case':'worktree-confirm-cancel-then-safe-remove-and-refresh',**s.finish()})
            git('show-ref', '--verify', 'refs/heads/feature/scoped')
            worktrees = git('worktree', 'list', '--porcelain', '-z').stdout.split(b'\0')
            assert b'worktree ' + os.fsencode(tree.resolve()) not in worktrees, worktrees
        except AssertionError:
            transcript = [line.strip() for line in s.text().splitlines() if line.strip()]
            print(json.dumps({'transcript': transcript[-35:], 'rex_calls': (root/'rex-calls.jsonl').read_text().splitlines()[-20:]}, ensure_ascii=False, indent=2))
            raise
        finally:
            s.close()

        (root/'current-context.json').unlink()
        assert set((root/'killed').read_text().splitlines()) == {'session:first', 'session:second'}
        # Verify literal labels resolve to live IDs and unconnected aliases stay absent.
        (root/'killed').write_text('session:first\n')
        saved_configuration = cfg.read_text()
        wanted, wrong = root/'wanted', root/'wrong'
        wanted.mkdir(); wrong.mkdir()
        literal_env = {'REXUE_STATE_DIR': str(root/'literal-state')}
        for literal_name in ['📁 chosen', ' chosen']:
            (root/'fixture.json').write_text(json.dumps({'name': literal_name, 'path': str(wanted)}))
            cfg.write_text('strict_mode=true\n[tui]\npreview=false\n' +
                           '\n'.join('[[session]]\nname='+json.dumps(n, ensure_ascii=False)+'\npath='+json.dumps(str(p)) for n,p in [(literal_name,wanted),('chosen',wrong)]))
            before_calls = len((root/'rex-calls.jsonl').read_text().splitlines())
            text = run_case('literal-session-name-'+literal_name[0], ['picker', '--query='+literal_name[0]],
                            lambda s: (s.expect('>  └──   ' + literal_name), s.send(b'\r')), env_extra=literal_env)
            assert 'session:second' in text
            new_calls = [json.loads(line) for line in (root/'rex-calls.jsonl').read_text().splitlines()[before_calls:]]
            assert not any(call[0]=='new' for call in new_calls), new_calls
            if literal_name[0]=='📁':
                key = 'name="chosen"\n'
                cfg.write_text(cfg.read_text().replace(key, key+'alias="hidden"\n', 1))
                before_calls = len((root/'rex-calls.jsonl').read_text().splitlines())
                def absent_alias(s):
                    s.expect(literal_name)
                    s.send(b'/hidden')
                    s.expect('0/0')
                    deadline = time.monotonic() + 0.5
                    s.until(lambda: time.monotonic() >= deadline or s.proc.poll() is not None,
                            'alias cancellation check timed out', timeout=2)
                    assert s.proc.poll() is None, 'unconnected alias created a session'
                    s.send(b'\x1b')
                run_case('unconnected-config-alias-is-not-listed', ['picker'], absent_alias, env_extra=literal_env)
                new_calls = [json.loads(line) for line in (root/'rex-calls.jsonl').read_text().splitlines()[before_calls:]]
                assert not any(call[0]=='new' for call in new_calls), new_calls

        cfg.write_text(saved_configuration)

        # Missing fzf and failed/old fzf must fail before contacting Rex.
        isolated = root / 'isolated'
        isolated.mkdir()
        before = (root/'rex-calls.jsonl').read_bytes()
        for label, script, expected in [
            ('missing-fzf', None, 'system fzf is required'),
            ('old-fzf', '#!/bin/sh\nprintf "0.60.0\\n"\n', 'fzf 0.63 or newer'),
            ('fzf-error', '#!/bin/sh\nif [ "$1" = --version ]; then printf "0.74.5\\n"; else exit 2; fi\n', 'fzf exited unexpectedly'),
        ]:
            if script is not None:
                executable(isolated/'fzf', script)
            for source in [[], ['--rex']]:
                result = subprocess.run([*([binary]+base), 'picker', *source], env=dict(os.environ, PATH=str(isolated)), capture_output=True, text=True, timeout=8)
                assert result.returncode == 1 and expected in result.stderr, (label, source, result)
                checks.append({'case': label + ('-rex' if source else ''), 'exit': result.returncode})
            if label != 'fzf-error':
                assert (root/'rex-calls.jsonl').read_bytes() == before
        calls = [json.loads(line) for line in (root/'rex-calls.jsonl').read_bytes()[len(before):].splitlines()]
        assert not any(call[0] in ['new', 'kill', 'focus'] or call[:2] == ['session', 'rename'] for call in calls), calls
    receipt = json.dumps({'system_fzf': subprocess.check_output(['fzf','--version'], text=True).strip(), 'pty': checks}, ensure_ascii=False, indent=2)
    if args.output:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(receipt + '\n')
    print(receipt)


if __name__ == '__main__':
    sys.exit(child() if len(sys.argv) > 1 and sys.argv[1] == '--child' else main())

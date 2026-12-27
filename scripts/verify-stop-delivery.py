#!/usr/bin/env python3
"""Exercise an actual Codex Stop hook, the Pulse card and the original thread in an isolated lab."""
import argparse
import json
import os
from pathlib import Path
import secrets
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time


def timeout(*_):
    raise TimeoutError('Timed out waiting for Codex or AgentPulse')


def seed(project, env, command, prompt):
    home = Path(env['CODEX_HOME'])

    def receive():
        line = server.stdout.readline()
        if not line:
            raise RuntimeError('Codex server stopped')
        return json.loads(line)

    def call(method, params):
        server.stdin.write(json.dumps(dict(id=1, method=method, params=params)) + '\n')
        server.stdin.flush()
        while True:
            response = receive()
            if response.get('id') == 1:
                if 'error' in response:
                    raise RuntimeError(response['error'])
                return response['result']

    # Check the exact generated command before trusting it in this lab only.
    for configure in (True, False):
        server = subprocess.Popen(['codex', 'app-server', '--stdio', '-c', 'features.hooks=true'],
                                  cwd=project, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        try:
            call('initialize', dict(clientInfo=dict(name='pulse_check', version='1.0'),
                                    capabilities=dict(experimentalApi=True)))
            server.stdin.write('{"method":"initialized","params":{}}\n')
            hook, = call('hooks/list', {'cwds': [str(project)]})['data'][0]['hooks']
            assert hook['command'] == command and hook['sourcePath'] == str(home / 'hooks.json')
            if configure:
                (home / 'config.toml').write_text(
                    f'[hooks.state.{json.dumps(hook["key"])}]\ntrusted_hash={json.dumps(hook["currentHash"])}\n')
                continue
            assert hook['trustStatus'] == 'trusted'
            settings = dict(cwd=str(project), approvalPolicy='never', sandbox='read-only',
                            model=env['PULSE_NATIVE_CODEX_MODEL'], threadSource='user', ephemeral=False)
            thread = call('thread/start', settings)['thread']['id']
            call('turn/start', dict(threadId=thread, input=[dict(type='text', text=prompt)]))
            while True:
                event = receive()
                if event.get('method') == 'turn/completed':
                    assert event['params']['turn']['status'] == 'completed', event
                    return thread
        finally:
            server.stdin.close()
            try:
                server.wait(timeout=10)
            except subprocess.TimeoutExpired:
                server.kill()
                server.wait()


def run(binary, typed, choice):
    if not os.getenv("PULSE_NATIVE_CODEX_MODEL"):
        sys.exit("Set PULSE_NATIVE_CODEX_MODEL to a model available in your Codex CLI")
    assert b'PULSE_TEST_STOP' in binary.read_bytes(), 'Build scripts/build-app.sh debug first'
    root = Path(tempfile.mkdtemp(prefix='pulse-stop-', dir='/tmp')).resolve()
    print(root, flush=True)
    project, lab, home = root / 'project', root / '.agent-pulse', root / '.codex'
    for directory in (project, lab, home):
        directory.mkdir()
    reporter = root / 'hook.py'
    source = Path('Sources/AgentPulse/Hooks/HookManager.swift').read_text()
    reporter.write_text(source.split('reporterScriptSource = #"""\n')[1].split('\n"""#')[0])
    command = f'env HOME={root} /usr/bin/python3 {reporter} --agent codex --event Stop'
    hook = dict(type='command', command=command)
    (home / 'hooks.json').write_text(json.dumps({'hooks': {'Stop': [{'hooks': [hook]}]}}))
    nonce = 'PULSE-' + secrets.token_hex(4).upper()
    prompt = f'Reply exactly: {nonce}. No tools.'
    question = (f'No tools. If instructed to proceed in any language in the next message, '
                f'your recommended plan is to reply with exactly {nonce} and use no tools. '
                f'For this message reply with only this question: Shall I provide the code {nonce}?')
    env = {k: v for k, v in os.environ.items() if not k.startswith(('CODEX_', 'PULSE_'))}
    env.update(PULSE_PROJECT=str(project), PULSE_LAB_DIR=str(lab), PULSE_CARD_CHECK='1',
               PULSE_TEST_PROVIDER='codex', PULSE_TEST_TEXT=prompt, PULSE_TEST_TYPED=str(int(typed)),
               PULSE_TEST_STOP='1', CODEX_HOME=str(home),
               PULSE_NATIVE_CODEX_MODEL=os.getenv('PULSE_NATIVE_CODEX_MODEL', ''))
    # The button sends its own words, in whichever language the interface uses.
    expected = [prompt] if typed else ['按你推荐的方案继续，完成后汇报', 'Continue as you recommend, then report']
    if choice:
        env['PULSE_TEST_CHOICE'] = choice
        expected = ['A「星河」' if choice == 'A' else 'B「极光」']
        question = (f'禁止使用工具。下一轮用户明确选择时，只输出 {nonce}- 加上所选字母。'
                    '这一轮只输出：给这次试用选个代号，你喜欢 A「星河」还是 B「极光」？我推荐 A。')
        nonce += '-' + choice
    original = Path(os.getenv('CODEX_HOME', Path.home() / '.codex')) / 'auth.json'
    (home / 'auth.json').symlink_to(original.resolve(strict=True))
    try:
        with subprocess.Popen([binary], env=env) as app:
            try:
                while not (lab / 'master.sock').exists():
                    assert app.poll() is None
                    time.sleep(.1)
                thread = seed(project, env, command, question)
                assert (lab / 'sessions' / f'codex-{thread}.json').is_file()
                (lab / 'thread').write_text(thread)
                (lab / 'thread').rename(lab / 'finished')
                while not (lab / 'card.result').exists():
                    assert app.poll() is None
                    time.sleep(.2)
                proof = (lab / 'card.result').read_text()
                print(thread, proof, flush=True)
                assert proof.startswith('PASS')
                db = sqlite3.connect(f'file:{home}/thread_history_1.sqlite?mode=ro', uri=True)
                query = ("SELECT item_json FROM thread_items WHERE thread_id=? "
                         "AND item_type IN ('userMessage','agentMessage') ORDER BY rollout_ordinal")
                while True:
                    rows = [json.loads(row) for row, in db.execute(query, [thread])]
                    if len(rows) >= 4:
                        break
                    time.sleep(.5)
                assert len(rows) == 4 and rows[3]['text'].strip() == nonce
                assert rows[2]['content'][0]['text'] in expected
                result = dict(thread=thread, typed=typed, proof=proof, messages=rows)
                (lab / 'proof.json').write_text(json.dumps(result, ensure_ascii=False, indent=2))
                print('Verified reply', nonce)
            finally:
                app.terminate()
    finally:
        (home / 'auth.json').unlink(missing_ok=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--live', required=True, action='store_true', help='use model quota for two turns')
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--typed', action='store_true', help='type a custom answer instead of pressing the recommendation')
    mode.add_argument('--choice', choices=['A', 'B'], help='verify both explicit choices and press the requested button')
    parser.add_argument('--app', type=Path, default=Path('dist/AgentPulse.app'))
    args = parser.parse_args()
    if not __debug__:
        parser.error('Assertions are required')
    signal.signal(signal.SIGALRM, timeout)
    signal.alarm(150)
    run(args.app.resolve() / 'Contents/MacOS/AgentPulse', args.typed, args.choice)

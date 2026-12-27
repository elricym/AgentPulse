#!/usr/bin/env python3
"""Drive the debug .app through its local desktop pipe, then hand the same ID to an external CLI."""
import json
import os
from pathlib import Path
import secrets
import shlex
import subprocess
import sys
import tempfile
import time
import traceback


def request(action, key='', text='', option=''):
    print(json.dumps(dict(Action=action, ID=key, Text=text, Option=option)), flush=True)
    return json.loads(sys.stdin.readline())


def wait_for(group, answer):
    last = None
    for _ in range(100):
        entries = [row for row in request('feed')['Items'] if row['Session'] == group]
        heads = [row for row in entries if row['ID'].startswith('native:')]
        assert len(heads) <= 1, 'multiple heads'
        if heads:
            row = heads[0]
            if row['State'] != last:
                last = row['State']
                print(last, file=sys.stderr, flush=True)
            if last in ('失败', '结果未知'):
                raise RuntimeError(row['Body'][:500])
            if row.get('CanReply') and row['Body'].strip() == answer:
                return row['ID'], [r['Body'].strip() for r in entries]
        time.sleep(1)
    raise TimeoutError('No confirmed answer in AgentPulse')


def peer(provider, native, cwd, prompt):
    env = {k: v for k, v in os.environ.items() if not k.startswith(('CODEX_', 'PULSE_')) or k == 'CODEX_HOME'}
    if provider == 'claude':
        command = ['claude', '-p', '--resume', native, '--tools', '', '--output-format', 'json',
                   '--setting-sources', 'user', '--strict-mcp-config', '--settings', '{"disableAllHooks":true}']
    else:
        command = [os.getenv('PULSE_PEER', 'codex'), 'exec', '-m', os.environ['PULSE_NATIVE_CODEX_MODEL'],
                   '-c', 'features.hooks=false', '--sandbox', 'read-only', '--json', '--skip-git-repo-check', 'resume', native, '-']
    result = subprocess.run(command, cwd=cwd, input=prompt, env=env, capture_output=True, text=True, timeout=100)
    if result.returncode:
        raise RuntimeError(f'{provider} peer failed ({result.returncode}): {result.stderr[-300:]}')
    if provider == 'claude':
        response = json.loads(result.stdout)
        assert response['session_id'] == native and not response['is_error']
    else:
        assert any(e.get('thread_id') == native for e in map(json.loads, result.stdout.splitlines()))


def drive(lab, provider):
    cwd = os.environ['PULSE_PROJECT']
    a, b = secrets.token_hex(4), secrets.token_hex(4)
    response = request('nativeNew', cwd, f'Remember A={a}. Reply only READY. No tools.', provider)
    assert not response['Error'], response['Error']
    group = response['Selected']
    first, rows = wait_for(group, 'READY')
    assert rows == ['READY']
    keys = json.loads((lab / 'native-sessions.json').read_text())
    native = next(k.removeprefix(provider + '-') for k, v in keys.items() if 'session:' + v == group)
    print(f'{provider} thread {native}', file=sys.stderr, flush=True)
    peer(provider, native, cwd, f'Remember B={b}. Reply with just the value of A. No tools.')
    second, rows = wait_for(group, a)
    assert rows == [a, 'READY'] and first != second
    assert request('reply', first, 'Stale request must be rejected')['Error']
    assert not request('reply', second, 'Only output the value of A then a slash then B. No tools.')['Error']
    _, rows = wait_for(group, f'{a}/{b}')
    assert rows == [f'{a}/{b}', a, 'READY']
    print('PASS original ID, external history, stale action rejected and context recovered', file=sys.stderr)


def launch(provider):
    if provider == 'codex' and not os.getenv("PULSE_NATIVE_CODEX_MODEL"):
        sys.exit("Set PULSE_NATIVE_CODEX_MODEL to a model available in your Codex CLI")
    binary = Path('dist/AgentPulse.app/Contents/MacOS/AgentPulse').resolve()
    assert b'PULSE_LAB_DIR' in binary.read_bytes(), 'Build ./scripts/build-app.sh debug first'
    root = Path(tempfile.mkdtemp(prefix='pulse-handoff-')).resolve()
    lab, project = root / 'lab', root / 'project'
    lab.mkdir()
    project.mkdir()
    receiver = root / 'receiver'
    receiver.write_text('#!/bin/sh\nexec ' + shlex.join([sys.executable, str(Path(__file__).resolve()), 'pipe', provider]) + '\n')
    receiver.chmod(0o700)
    print(root, flush=True)
    env = dict(os.environ, PULSE_RECEIVER=str(receiver), PULSE_LAB_DIR=str(lab), PULSE_PROJECT=str(project),
               PULSE_NATIVE_CODEX_MODEL=os.getenv('PULSE_NATIVE_CODEX_MODEL', ''))
    with subprocess.Popen([binary], env=env) as app:
        try:
            for _ in range(360):
                if (lab / 'result').exists():
                    return (lab / 'result').read_text() == 'PASS'
                if app.poll() is not None:
                    raise RuntimeError('AgentPulse exited')
                time.sleep(1)
            raise TimeoutError('No desktop pipe response')
        finally:
            app.terminate()


if __name__ == '__main__':
    if len(sys.argv) != 3 or sys.argv[2] not in ('codex', 'claude') or not __debug__:
        sys.exit('Usage: python3 scripts/verify-native-handoff.py --live codex|claude (uses model quota)')
    if sys.argv[1] == '--live':
        sys.exit(0 if launch(sys.argv[2]) else 1)
    if sys.argv[1] != 'pipe':
        sys.exit(2)
    lab = Path(os.environ['PULSE_LAB_DIR'])
    try:
        drive(lab, sys.argv[2])
    except Exception:
        traceback.print_exc()
        (lab / 'result').write_text('FAIL')
        sys.exit(1)
    (lab / 'result').write_text('PASS')

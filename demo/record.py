#!/usr/bin/env python3
"""Record demo/boomer.cast: Neovim with Boomer, driven by the fake agent.

Runs Neovim in a pseudo-terminal, types into it and saves the output as an
asciicast v2 recording. The agent is tests/support/fake replaying a scenario
built here, so the recording is the same every time and needs no network.

    PYTHONPATH=/path/to/pyte python3 demo/record.py [output.cast]

pyte (a terminal emulator, pip install pyte) lets the script wait for text
to appear on screen instead of guessing timings. The first run downloads and
compiles the C++ tree-sitter parser into demo/.runtime (needs a C compiler).

The demo: ask about a selection and approve the proposed edit, complete
/model's argument, answer the agent's question, steer the running turn with
another prompt, and switch mode with <S-Tab>.
"""

import fcntl
import io
import json
import os
import pty
import re
import select
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile
import termios
import threading
import time
import urllib.request

import pyte

# 80 columns render (agg, font size 16) about 790px wide, which fits GitHub's
# README column without scaling.
COLS, ROWS = 80, 36
DEMO = os.path.dirname(os.path.abspath(__file__))
FILE = os.path.join(DEMO, 'expand.cpp')
OUT = sys.argv[1] if len(sys.argv) > 1 else os.path.join(DEMO, 'boomer.cast')

# The C++ parser and highlight queries (Neovim bundles only C's), built into
# demo/.runtime, which demo/init.lua adds to 'runtimepath'.
RUNTIME = os.path.join(DEMO, '.runtime')
GRAMMAR = 'https://github.com/tree-sitter/tree-sitter-cpp/archive/refs/tags/v0.23.4.tar.gz'
QUERIES = (
    'https://raw.githubusercontent.com/nvim-treesitter/nvim-treesitter/'
    '46378f2964dad5cbbfb2f35a6035561f782f4e30/runtime/queries/cpp/highlights.scm'
)

with open(FILE) as f:
    SOURCE = f.read()
FIRST, LAST = 5, 11
SELECTED = SOURCE.splitlines()[FIRST - 1 : LAST]
QUESTION = 'why does this crash?'
PROMPT = (
    f'{QUESTION}\n\nexpand.cpp:{FIRST}-{LAST}\n```cpp\n' + '\n'.join(SELECTED) + '\n```'
)
FOLLOW_UP = 'add a regression test'
STEER = 'also test an empty vector'
FIXED = SOURCE.replace(
    '    for (auto it = v.begin(); it != v.end(); ++it) {\n'
    '        if (it->starts_with("#")) {\n'
    '            v.push_back(*it);\n',
    '    for (size_t i = 0, n = v.size(); i < n; ++i) {\n'
    '        if (v[i].starts_with("#")) {\n'
    '            v.push_back(v[i]);\n',
)
assert FIXED != SOURCE
ANSWER = (
    '`push_back` can reallocate `v`, which leaves `it` dangling, and '
    '`v.end()` moves with every append, so copies get copied again. '
    'Looping by index up to the original size fixes both.'
)
TEST = (
    'A GoogleTest case for it:\n\n'
    '```cpp\n'
    'TEST(Expand, CopiesHeaders) {\n'
    '    std::vector<std::string> lines{"#a", "b", "#c"};\n'
    '    expand(lines);\n'
    '    EXPECT_EQ(lines.size(), 5);\n'
    '}\n'
    '```\n\n'
)
STEERED = 'Added `Expand.Empty` too: an empty vector stays empty.'

MODELS = [('sonnet', 'Claude Sonnet 4.5'), ('gpt-5', 'GPT-5')]


# Scenario steps for tests/support/fake (see tests/scenarios/README.md).


def expect(method, params, name):
    return {
        'op': 'expect_request',
        'message': {'id': {'capture': name}, 'method': method, 'params': params},
    }


def respond(name, result):
    return {'op': 'send_response', 'message': {'id': {'ref': name}, 'result': result}}


def ask(id, method, params, result):
    return [
        {'op': 'send_request', 'message': {'id': id, 'method': method, 'params': params}},
        {'op': 'expect_response', 'message': {'id': id, 'result': result}},
    ]


def update(**u):
    return {
        'op': 'send_notification',
        'messages': [
            {'method': 'session/update', 'params': {'sessionId': 's1', 'update': u}}
        ],
    }


def delay(ms):
    return {'op': 'delay', 'ms': ms}


def stream(text, words=6, ms=110):
    """Agent text in chunks of a few words."""
    parts, out = text.split(' '), []
    for i in range(0, len(parts), words):
        piece = ' '.join(parts[i : i + words]) + (' ' if i + words < len(parts) else '')
        out += [
            update(sessionUpdate='agent_message_chunk', content={'type': 'text', 'text': piece}),
            delay(ms),
        ]
    return out


def model_option(current):
    return {
        'id': 'model',
        'category': 'model',
        'name': 'Model',
        'type': 'select',
        'currentValue': current,
        'options': [{'value': v, 'name': n} for v, n in MODELS],
    }


def prompt(text, name):
    return expect(
        'session/prompt', {'sessionId': 's1', 'prompt': [{'type': 'text', 'text': text}]}, name
    )


def tool(id, title, kind, **extra):
    return update(sessionUpdate='tool_call', toolCallId=id, title=title, kind=kind, **extra)


scenario = {
    'version': 1,
    'profile': 'acp-v1',
    'step_timeout_ms': 30000,
    'timeout_ms': 120000,
    'steps': [
        expect(
            'initialize',
            {
                'protocolVersion': 1,
                'clientCapabilities': {'elicitation': {'form': {}}},
                'clientInfo': {'name': 'boomer', 'version': '0.1.0'},
            },
            'init',
        ),
        respond(
            'init',
            {
                'protocolVersion': 1,
                'agentCapabilities': {},
                'authMethods': [],
                '_meta': {'steering': {'supported': True}},
            },
        ),
        expect('session/new', {'cwd': DEMO, 'mcpServers': []}, 'new'),
        respond(
            'new',
            {
                'sessionId': 's1',
                'configOptions': [model_option('sonnet')],
                'modes': {
                    'currentModeId': 'agent',
                    'availableModes': [
                        {'id': 'agent', 'name': 'Agent'},
                        {'id': 'plan', 'name': 'Plan'},
                    ],
                },
            },
        ),
        # 1. A question about the selection: read, propose an edit, explain.
        prompt(PROMPT, 'p1'),
        delay(500),
        tool('t1', 'Read expand.cpp', 'read', status='completed'),
        delay(400),
        tool(
            't2',
            'Edit expand.cpp',
            'edit',
            status='pending',
            content=[{'type': 'diff', 'path': FILE, 'oldText': SOURCE, 'newText': FIXED}],
        ),
        *ask(
            'permission1',
            'session/request_permission',
            {
                'sessionId': 's1',
                'toolCall': {'toolCallId': 't2', 'title': 'Edit expand.cpp', 'kind': 'edit'},
                'options': [
                    {'optionId': 'allow', 'name': 'Allow once', 'kind': 'allow_once'},
                    {'optionId': 'always', 'name': 'Always allow', 'kind': 'allow_always'},
                    {'optionId': 'deny', 'name': 'Deny', 'kind': 'reject_once'},
                ],
            },
            {'outcome': {'outcome': 'selected', 'optionId': 'allow'}},
        ),
        update(sessionUpdate='tool_call_update', toolCallId='t2', status='completed'),
        delay(300),
        *stream(ANSWER),
        update(sessionUpdate='usage_update', used=23400, size=200000),
        respond('p1', {'stopReason': 'end_turn'}),
        # 2. /model, completed in the prompt.
        expect(
            'session/set_config_option',
            {'sessionId': 's1', 'configId': 'model', 'value': 'gpt-5'},
            'model',
        ),
        respond('model', {'configOptions': [model_option('gpt-5')]}),
        # 3. A follow-up: the agent asks a question, then writes the test while
        # another prompt is steered into the turn.
        prompt(FOLLOW_UP, 'p2'),
        delay(600),
        *ask(
            'question1',
            'elicitation/create',
            {
                'sessionId': 's1',
                'mode': 'form',
                'message': 'Which test framework?',
                'requestedSchema': {
                    'type': 'object',
                    'properties': {
                        'framework': {'type': 'string', 'enum': ['GoogleTest', 'Catch2']}
                    },
                    'required': ['framework'],
                },
            },
            {'action': 'accept', 'content': {'framework': 'GoogleTest'}},
        ),
        delay(300),
        *stream(TEST, words=5, ms=140),
        expect(
            '_session/steering',
            {
                'sessionId': 's1',
                'prompt': [{'type': 'text', 'text': STEER}],
                '_meta': {'steering': {'idleBehavior': 'promptRequired'}},
            },
            'steer',
        ),
        respond('steer', {'outcome': 'injected'}),
        delay(500),
        tool('t3', 'Edit expand_test.cpp', 'edit', status='completed'),
        delay(300),
        *stream(STEERED),
        update(sessionUpdate='usage_update', used=41800, size=200000),
        respond('p2', {'stopReason': 'end_turn'}),
        # 4. <S-Tab> switches mode.
        expect('session/set_mode', {'sessionId': 's1', 'modeId': 'plan'}, 'mode'),
        respond('mode', {}),
    ],
}


def build_runtime():
    """Build the C++ parser (needs a C compiler) unless demo/.runtime has it."""
    parser = os.path.join(RUNTIME, 'parser', 'cpp.so')
    queries = os.path.join(RUNTIME, 'queries', 'cpp', 'highlights.scm')
    if os.path.exists(parser) and os.path.exists(queries):
        return
    os.makedirs(os.path.dirname(parser), exist_ok=True)
    os.makedirs(os.path.dirname(queries), exist_ok=True)
    with tempfile.TemporaryDirectory() as tmp:
        with urllib.request.urlopen(GRAMMAR) as res:
            tarfile.open(fileobj=io.BytesIO(res.read())).extractall(tmp, filter='data')
        (top,) = os.listdir(tmp)
        src = os.path.join(tmp, top, 'src')
        cc = os.environ.get('CC') or shutil.which('cc') or 'gcc'
        subprocess.run(
            [cc, '-O2', '-shared', '-fPIC', '-I', src]
            + [os.path.join(src, f) for f in ('parser.c', 'scanner.c')]
            + ['-o', parser],
            check=True,
        )
    with urllib.request.urlopen(QUERIES) as res, open(queries, 'wb') as f:
        f.write(res.read())


class Screen(pyte.Screen):
    """A pyte screen whose replies (cursor position, device attributes) reach
    the program, like a real terminal's."""

    reply = None

    def write_process_input(self, data):
        if self.reply:
            self.reply(data)


# Neovim asks for the background color at startup (OSC 11, ended by BEL or ST)
# and warns if the terminal does not answer; answer dark, as most themes are.
BACKGROUND = re.compile(rb'\x1b\]11;\?(\x07|\x1b\\)')
# pyte prints DCS strings (Neovim's XTGETTCAP queries) that terminals hide.
DCS = re.compile(rb'\x1bP[^\x1b]*\x1b\\')


class Recorder:
    def __init__(self):
        self.screen = Screen(COLS, ROWS)
        self.screen.reply = lambda data: os.write(self.fd, data.encode())
        self.stream = pyte.ByteStream(self.screen)
        self.events, self.lock = [], threading.Lock()
        self.start = None
        self.stopped = False

    def spawn(self, argv, env):
        pid, fd = pty.fork()
        if pid == 0:
            os.chdir(DEMO)
            os.execvpe(argv[0], argv, env)
        fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack('HHHH', ROWS, COLS, 0, 0))
        self.pid, self.fd = pid, fd
        self.start = time.monotonic()
        threading.Thread(target=self.read, daemon=True).start()

    def read(self):
        while True:
            try:
                ready, _, _ = select.select([self.fd], [], [], 0.1)
                if not ready:
                    continue
                data = os.read(self.fd, 65536)
            except OSError:
                return
            if not data:
                return
            for m in BACKGROUND.finditer(data):
                os.write(self.fd, b'\x1b]11;rgb:1e1e/1e1e/2e2e' + m.group(1))
            with self.lock:
                if not self.stopped:
                    self.events.append((time.monotonic() - self.start, data))
                self.stream.feed(DCS.sub(b'', data))

    def text(self):
        with self.lock:
            return '\n'.join(self.screen.display)

    def wait(self, needle, timeout=15):
        deadline = time.monotonic() + timeout
        while needle not in self.text():
            if time.monotonic() > deadline:
                sys.exit(f'timed out waiting for {needle!r}:\n{self.text()}')
            time.sleep(0.05)

    def keys(self, data, pause=0.0):
        os.write(self.fd, data.encode())
        time.sleep(pause)

    def type(self, text, each=0.045):
        for ch in text:
            self.keys(ch, each)

    def choose(self, label, pause=1.2):
        """Answer a vim.ui.select() list (inputlist) with `label`'s number."""
        self.wait('Type number and <Enter>')
        m = re.search(r'^(\d+): ' + re.escape(label) + r'\s*$', self.text(), re.M)
        if not m:
            sys.exit(f'no {label!r} in:\n{self.text()}')
        time.sleep(pause)
        self.keys(m.group(1), 0.35)
        self.keys('\r')

    def snapshot(self, name):
        with open(os.path.join(tempfile.gettempdir(), f'boomer-demo-{name}.txt'), 'w') as f:
            f.write(self.text() + '\n')

    def save(self, path):
        with self.lock:
            self.stopped = True
            events = list(self.events)
        header = {
            'version': 2,
            'width': COLS,
            'height': ROWS,
            'timestamp': int(time.time()),
            'idle_time_limit': 2,
            'env': {'TERM': 'xterm-256color', 'SHELL': '/bin/sh'},
            'title': 'boomer.nvim',
        }
        with open(path, 'w') as f:
            f.write(json.dumps(header) + '\n')
            for t, data in events:
                text = data.decode('utf-8', 'replace')
                f.write(json.dumps([round(t, 4), 'o', text]) + '\n')


def main():
    build_runtime()
    tmp = tempfile.mkdtemp(prefix='boomer-demo-')
    path = os.path.join(tmp, 'scenario.json')
    with open(path, 'w') as f:
        json.dump(scenario, f)
    env = dict(
        os.environ,
        TERM='xterm-256color',
        COLORTERM='truecolor',
        BOOMER_SCENARIO=path,
        XDG_CONFIG_HOME=os.path.join(tmp, 'config'),
        XDG_DATA_HOME=os.path.join(tmp, 'data'),
        XDG_STATE_HOME=os.path.join(tmp, 'state'),
        XDG_CACHE_HOME=os.path.join(tmp, 'cache'),
    )
    nvim = os.environ.get('NVIM_BIN', 'nvim')
    r = Recorder()
    r.spawn([nvim, '-u', os.path.join(DEMO, 'init.lua'), '-i', 'NONE', 'expand.cpp'], env)

    # 1. Ask about a selection; approve the proposed edit.
    r.wait('starts_with')
    time.sleep(0.8)
    r.keys(f'{FIRST}G', 0.3)
    r.keys('V', 0.15)
    for _ in range(LAST - FIRST):
        r.keys('j', 0.08)
    time.sleep(0.3)
    r.keys(':', 0.2)
    r.type('Boomer ' + QUESTION)
    time.sleep(0.4)
    r.keys('\r')
    r.choose('Allow once', pause=1.6)
    r.wait('fixes both')
    r.wait('| ready')
    r.snapshot('1-answer')
    time.sleep(1.2)

    # 2. Into the chat: complete /model's argument.
    r.keys('\x17j', 0.3)
    r.keys('GA', 0.3)
    r.type('/model ')
    time.sleep(0.3)
    r.keys('\x18\x0f', 0.9)
    r.snapshot('2-menu')
    r.keys('\x0e', 0.7)
    r.keys('\r', 0.4)
    r.keys('\r')
    r.wait('GPT-5 |')
    r.snapshot('2-model')
    time.sleep(1.0)

    # 3. A follow-up: answer the agent's question, then steer the turn.
    r.type(FOLLOW_UP)
    time.sleep(0.3)
    r.keys('\r')
    r.choose('GoogleTest')
    r.wait('EXPECT_EQ')
    time.sleep(0.2)
    r.type(STEER)
    time.sleep(0.3)
    r.keys('\r')
    r.wait('stays empty')
    r.wait('| ready')
    r.snapshot('3-steered')
    time.sleep(1.5)

    # 4. Switch mode.
    r.keys('\x1b[Z')
    r.wait('| Plan |')
    r.snapshot('4-plan')
    time.sleep(2.0)

    r.save(OUT)
    r.keys('\x1b:qa!\r')
    try:
        os.waitpid(r.pid, 0)
    except ChildProcessError:
        pass
    output = b''.join(data for _, data in r.events).decode('utf-8', 'replace')
    problem = re.search(r'did not respond|\bE\d{2,4}:|stack traceback|Press ENTER', output)
    if problem:
        os.remove(OUT)
        sys.exit(f'Neovim showed {problem.group(0)!r}; recording discarded')
    print(f'wrote {OUT} ({r.events[-1][0]:.1f}s)')


if __name__ == '__main__':
    main()

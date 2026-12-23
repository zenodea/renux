"""Read-only host metrics for Overtop, or Linux procfs with btop/top."""
import asyncio
import json
import os
import re
import shutil
import signal
import sys


def _method(description, required=(), **properties):
    return {
        "description": description,
        "input_schema": {"type": "object", "properties": properties,
                         "required": list(required), "additionalProperties": False},
        "output_schema": {"type": "object"},
    }


_LIMIT = {"type": "integer", "minimum": 1, "maximum": 50, "default": 20}
_SINCE = {"type": "string", "pattern": "^[1-9][0-9]{0,3}[smhd]$", "description": "Duration, e.g. 1h."}
METHODS = {
    "state": _method("Launch cwd, monitor backend and supported queries. History requires Overtop and recorded samples."),
    "hardware": _method("Host memory in bytes, load, uptime in seconds and available CPU/GPU percentages."),
    "processes": _method("Processes by resident RAM (bytes), largest first. No arguments or executable paths.",
                         limit=_LIMIT),
    "inspect": _method("One process by PID. Check start (Unix seconds) for PID reuse.", ("pid",),
                       pid={"type": "integer", "minimum": 1, "maximum": 2147483647}),
    "history": _method("Overtop only: newest recorded hardware samples in the interval, oldest first.",
                       ("since",), since=_SINCE, limit=_LIMIT),
}


def _program():
    overtop = shutil.which('overtop') or shutil.which(os.path.expanduser('~/.cargo/bin/overtop'))
    if overtop or sys.platform != 'linux':
        return overtop
    return shutil.which('btop') or shutil.which('top')


def available() -> bool:
    return bool(_program())


def _name(text):
    if not isinstance(text, str):
        raise ValueError('Invalid process name')
    return ''.join(c if c.isprintable() else '�' for c in text[:64])


def _linux(method, pid, limit):
    if method == 'hardware':
        with open('/proc/meminfo') as src:
            mem = {k: int(v) * 1024 for k, v, *_ in map(str.split, src)}
        with open('/proc/uptime') as src:
            uptime = int(float(src.read(128).split()[0]))
        return {'hardware': {'uptime': uptime, 'load': list(os.getloadavg()),
                             'ram_total': mem['MemTotal:'], 'ram_used': mem['MemTotal:'] - mem['MemAvailable:'],
                             'swap_total': mem['SwapTotal:'], 'swap_used': mem['SwapTotal:'] - mem['SwapFree:']}}

    with open('/proc/stat') as src:
        boot = next((int(row.split()[1]) for row in src if row.startswith('btime ')), None)
        if boot is None:
            raise ValueError('Boot time unavailable')
    hz, page = os.sysconf('SC_CLK_TCK'), os.sysconf('SC_PAGE_SIZE')

    def process(pid):
        with open(f'/proc/{pid}/stat', errors='replace') as src:
            # comm can itself contain spaces, parentheses and newlines. Fields resume at #3.
            name, _, rest = src.read(4096).partition('(')[2].rpartition(')')
        fields = rest.split()
        return {'pid': pid, 'name': _name(name), 'ppid': int(fields[1]), 'threads': int(fields[17]),
                'start': boot + int(fields[19]) // hz, 'ram': max(0, int(fields[21])) * page}

    if method == 'inspect':
        return {'process': process(pid)}
    rows, truncated = [], False
    with os.scandir('/proc') as entries:
        for index, entry in enumerate(entries):
            if index == 8192:
                truncated = True
                break
            if entry.name.isdecimal():
                try:
                    rows.append(process(int(entry.name)))
                except (OSError, IndexError, ValueError):
                    continue  # Exited or inaccessible between enumeration and read.
    rows.sort(key=lambda row: row['ram'], reverse=True)
    return {'processes': rows[:limit], 'truncated': truncated or len(rows) > limit}


async def _query(program, *args):
    proc = await asyncio.create_subprocess_exec(
        program, '--json', *args, stdin=asyncio.subprocess.DEVNULL, stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.DEVNULL, start_new_session=True)
    try:
        await proc.stdout.readexactly(512 * 1024 + 1)
        raise RuntimeError('Overtop response too large')
    except asyncio.IncompleteReadError as end:
        if await proc.wait():
            raise RuntimeError('Overtop query failed or sample unavailable') from None
        reply = json.loads(end.partial)
        # Older Overtop v1 builds omit the truncation marker. Ask for one
        # extra row on list queries so a full page still reports it correctly.
        if isinstance(reply, dict):
            reply.setdefault('truncated', False)
        if (not isinstance(reply, dict) or reply.get('schema_version') != 1 or reply.get('ok') is not True
                or reply.get('command') != args[0] or not isinstance(reply.get('truncated'), bool)
                or not isinstance(reply.get('data'), list if args[0] == 'processes' or '--since' in args else dict)):
            raise RuntimeError('Unexpected Overtop response')
        return reply
    finally:
        if proc.returncode is None:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            await proc.communicate()


def _number(n):
    if type(n) not in (int, float) or not -2**64 < n < 2**64:
        raise ValueError('Invalid metric')
    return n


def _metrics(row, keys):
    return {k: _number(row[k]) for k in keys.split() if row.get(k) is not None}


def _hardware(row):
    result = _metrics(row, 'cpu gpu vram_used vram_total ram_used ram_total swap_used swap_total '
                            'disk_used disk_total read_bps write_bps uptime')
    result['load'] = [_number(n) for n in row['load'][:3]]
    return result


def _process(row):
    if type(row['pid']) is not int or not 1 <= row['pid'] <= 2147483647:
        raise ValueError('Invalid PID')
    return {'pid': row['pid'], 'name': _name(row['name']),
            **_metrics(row, 'ppid start cpu gpu ram threads read_bps write_bps')}


async def _overtop(program, method, args, limit):
    if method == 'hardware':
        return {'hardware': _hardware((await _query(program, 'hardware'))['data'])}
    if method == 'inspect':
        reply = await _query(program, 'inspect', '--pid', str(args['pid']))
        process = _process(reply['data'])
        if process['pid'] != args['pid']:
            raise ValueError('Unexpected PID')
        return {'process': process}
    if method == 'history':
        reply = await _query(program, 'hardware', '--since', args['since'], '--limit', str(limit + 1))
        samples = [{'at': _number(r['at']), 'hardware': _hardware(r['hardware'])} for r in reply['data'][-limit:]]
        return {'samples': samples, 'truncated': reply['truncated'] or len(reply['data']) > limit}
    reply = await _query(program, 'processes', '--sort', 'ram', '--limit', str(limit + 1))
    return {'processes': [_process(r) for r in reply['data'][:limit]],
            'truncated': reply['truncated'] or len(reply['data']) > limit}


class Integration:
    def __init__(self, directory: str, cwd: str):
        program = _program()
        if not program:
            raise ValueError('No system monitor available')
        self.cwd = cwd
        self.backend = os.path.basename(program)
        self.argv = [os.path.abspath(program)]
        self.env = {}

    async def call(self, method: str, args: dict) -> dict:
        if not isinstance(method, str) or method not in METHODS or not isinstance(args, dict):
            raise ValueError('Invalid system request')
        schema = METHODS[method]['input_schema']
        if not set(schema['required']) <= args.keys() <= schema['properties'].keys():
            raise ValueError('Invalid system arguments')
        pid, limit = args.get('pid', 1), args.get('limit', _LIMIT['default'])
        if type(pid) is not int or not 1 <= pid <= 2147483647 or type(limit) is not int or not 1 <= limit <= 50:
            raise ValueError('Expected a positive PID and a limit of 1–50')
        if method == 'state':
            capabilities = ['hardware', 'processes', 'inspect']
            if self.backend == 'overtop':
                capabilities.append('history')
            return {'cwd': self.cwd, 'backend': self.backend, 'capabilities': capabilities}
        if method == 'history':
            if self.backend != 'overtop':
                raise ValueError('History requires Overtop')
            if not isinstance(args['since'], str) or not re.fullmatch(_SINCE['pattern'], args['since']):
                raise ValueError('Expected a positive duration such as 1h')
        try:
            async with asyncio.timeout(3):
                if self.backend == 'overtop':
                    return await _overtop(self.argv[0], method, args, limit)
                return await asyncio.to_thread(_linux, method, pid, limit)
        except TimeoutError:
            raise RuntimeError('System query timed out') from None
        except (OSError, ValueError, IndexError, KeyError, TypeError, AttributeError, RecursionError):
            raise RuntimeError('System metrics unavailable or invalid') from None

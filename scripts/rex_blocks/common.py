"""Helpers shared by the block integrations."""
import asyncio
import os
import re
import signal


class BlockError(RuntimeError):
    """An error with a stable code. docs/blocks/README.md lists the codes."""

    def __init__(self, code, message):
        super().__init__(message)
        self.code = code


class Integration:
    """What the plugin needs from a block: argv, env, call(method, args) and close()."""

    def __init__(self, *argv):
        self.argv = list(argv)
        self.env = {}

    async def close(self):
        pass


def method(description, required=(), **properties):
    return {
        'description': description,
        'input_schema': {'type': 'object', 'properties': properties,
                         'required': list(required), 'additionalProperties': False},
        'output_schema': {'type': 'object'},
    }


def _fits(value, schema):
    kind = schema['type']
    if kind == 'integer':
        return type(value) is int and schema.get('minimum', value) <= value <= schema.get('maximum', value)
    if kind == 'boolean':
        return type(value) is bool
    if kind == 'array':
        return (isinstance(value, list) and len(value) <= schema.get('maxItems', len(value))
                and all(_fits(item, schema['items']) for item in value))
    return (isinstance(value, str) and schema.get('minLength', 0) <= len(value) <= schema.get('maxLength', len(value))
            and ('pattern' not in schema or bool(re.fullmatch(schema['pattern'], value))))


def check(app, methods, name, args):
    """Reject a call that does not match the schema the method publishes."""
    if not isinstance(name, str) or name not in methods or not isinstance(args, dict):
        raise ValueError(f'Invalid {app} request')
    schema = methods[name]['input_schema']
    if not set(schema['required']) <= args.keys() <= schema['properties'].keys():
        raise ValueError(f'Invalid {app} arguments')
    for key, value in args.items():
        if not _fits(value, schema['properties'][key]):
            raise ValueError(f'Invalid {app} argument: {key}')


async def run(argv, limit, failure, **options):
    """Read up to limit bytes from a program. Return them and whether there were more."""
    proc = await asyncio.create_subprocess_exec(
        *argv, stdin=asyncio.subprocess.DEVNULL, stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.DEVNULL, start_new_session=True, **options)
    try:
        raw = await proc.stdout.readexactly(limit + 1)
        return raw[:limit], True
    except asyncio.IncompleteReadError as end:
        if await proc.wait():
            raise RuntimeError(failure) from None
        return end.partial, False
    finally:
        if proc.returncode is None:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            await proc.communicate()

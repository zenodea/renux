"""Web addresses and method schemas shared by the Rex plugin and both Chromium helpers."""
from urllib.parse import urlsplit


URL_ERROR = 'Expected an HTTP(S) URL without credentials, spaces or controls (max 4096 bytes)'


def web_origin(url):
    """Return the scheme, host and non-default port, or None for a rejected address."""
    if (not isinstance(url, str) or len(url) > 4096 or not url.isprintable() or ' ' in url
            or '\\' in url or len(url.encode()) > 4096):
        return None
    try:
        parts = urlsplit(url)
        port = parts.port
        host = parts.hostname
    except ValueError:
        return None
    if (parts.scheme not in ('http', 'https') or not host or parts.username is not None
            or parts.netloc.endswith(':')):
        return None
    if ':' in host:
        host = f'[{host}]'
    if port is not None and port != (443 if parts.scheme == 'https' else 80):
        host += ':' + str(port)
    return parts.scheme + '://' + host


def valid_url(url):
    return web_origin(url) is not None


def method(description, **properties):
    return {
        'description': description,
        'input_schema': {'type': 'object', 'properties': properties,
                         'required': list(properties), 'additionalProperties': False},
        'output_schema': {'type': 'object'},
    }

import json
import os
import re
import sys
import time
from http.client import HTTPException
from threading import Lock
from urllib.error import HTTPError
from urllib.parse import urlsplit
from urllib.request import HTTPRedirectHandler, HTTPSHandler, Request, build_opener


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


class PresignedHTTPS(HTTPSHandler):
    def https_request(self, req):
        unsigned = req.get_method() == 'PUT' and not req.has_header('Content-type')
        req = super().https_request(req)
        if unsigned:
            req.remove_header('Content-type')
        return req


def request(url, *, token=None, body=None, upload=None, headers=None, size=None):
    parsed = urlsplit(url)
    if parsed.scheme != 'https' or not parsed.hostname or parsed.username is not None:
        raise ValueError('expected an HTTPS endpoint')
    fields = dict(headers or {})
    if token:
        fields['Authorization'] = f'Bearer {token}'
    if body is not None:
        fields['Content-Type'] = 'application/json'
    data = json.dumps(body).encode() if body is not None else upload
    method = 'PUT' if upload is not None else 'POST' if body is not None else 'GET'
    req = Request(url, data=data, method=method, headers=fields)
    for attempt in range(3):
        try:
            with build_opener(NoRedirect, PresignedHTTPS).open(req, timeout=180) as response:
                if upload is not None:
                    return response.headers.get('ETag', '')
                if size is not None:
                    data = response.read(size + 1)
                    if len(data) != size:
                        raise ValueError('resource size mismatch')
                    return data
                return json.loads(response.read(36 << 20) or b'{}')
        except (OSError, HTTPException) as error:
            status = getattr(error, 'code', 0)
            print(json.dumps(dict(method=method, status=status, attempt=attempt + 1)), file=sys.stderr)
            if attempt == 2 or status not in (0, 408, 429, 500, 502, 503, 504):
                raise
            time.sleep(2 ** attempt)


class Mercury:
    def __init__(self, run_id, exchange):
        if not re.fullmatch('[1-9][0-9]*', run_id):
            raise ValueError('invalid build run ID')
        self.run_id = run_id
        self.exchange = exchange
        self.lock = Lock()
        self.token = exchange(run_id)
        exchange_url = urlsplit(os.environ.get('COSMOS_BUILD_AUTH_EXCHANGE_URL', ''))
        exchange_url = exchange_url._replace(path=exchange_url.path.rstrip('/'))
        self.runs_url = None
        if (exchange_url.scheme == 'https' and exchange_url.hostname and exchange_url.username is None
                and exchange_url.path.endswith('/internal/build-auth/exchange')):
            path = exchange_url.path.removesuffix('/build-auth/exchange') + '/build-runs'
            self.runs_url = exchange_url._replace(path=path, query='', fragment='').geturl()

    def call(self, endpoint, path, body=None, size=None):
        base = self.runs_url
        if not base:
            base = os.environ[f'COSMOS_BUILD_{endpoint}_URL'].rstrip('/')
            if endpoint != 'SPEC':
                base += '/build-runs'
        url = f'{base}/{self.run_id}/{path}'
        token = self.token
        try:
            return request(url, token=token, body=body, size=size)
        except HTTPError as error:
            if error.code != 401:
                raise
        with self.lock:
            if token == self.token:
                self.token = self.exchange(self.run_id)
        return request(url, token=self.token, body=body, size=size)

    def report(self, phase, status, message=''):
        external = os.environ['GITHUB_RUN_ID']
        repo = os.environ['GITHUB_REPOSITORY']
        event = dict(phase=phase, status=status, externalRunId=external,
                     externalRunUrl=f'https://github.com/{repo}/actions/runs/{external}',
                     runAttempt=int(os.environ['GITHUB_RUN_ATTEMPT']))
        if message:
            event['errorMessage'] = message
        self.call('CALLBACK', 'events', event)

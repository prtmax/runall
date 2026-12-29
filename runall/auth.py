import os
from urllib.parse import urlsplit

from .mercury_client import request


def exchange(run_id):
    url = os.environ['ACTIONS_ID_TOKEN_REQUEST_URL']
    separator = '&' if urlsplit(url).query else '?'
    assertion = request(url + separator + 'audience=cosmos-build',
                        token=os.environ['ACTIONS_ID_TOKEN_REQUEST_TOKEN'])['value']
    if not assertion:
        raise ValueError('empty GitHub assertion')
    reply = request(os.environ['COSMOS_BUILD_AUTH_EXCHANGE_URL'],
                    body={'runId': run_id, 'githubOidcToken': assertion})
    token = reply['accessToken']
    if not isinstance(token, str) or not token or any(char.isspace() for char in token):
        raise ValueError('invalid build credential')
    print(f'::add-mask::{token}', flush=True)
    return token

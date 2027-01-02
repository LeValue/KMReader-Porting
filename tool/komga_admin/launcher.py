"""Fixed, unprivileged loader for signed kmreader-admin releases on Debian."""
import argparse
import base64
import hashlib
import http.client
import json
import logging
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import threading
import types
import urllib.parse
import urllib.request


ROOT = Path(__file__).resolve().parent
REPO = 'LeValue/KMReader-Porting'
TAG = 'kmreader-admin'


class GitHubRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        target = urllib.parse.urlsplit(newurl)
        if (target.scheme != 'https' or target.username is not None or target.port not in (443, None)
                or target.hostname not in ('github.com', 'release-assets.githubusercontent.com',
                                           'objects.githubusercontent.com')):
            raise ValueError('Untrusted release redirect')
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def github(url, limit):
    # No inbound headers, Komga credentials, environment proxies or user-supplied URLs.
    client = urllib.request.build_opener(urllib.request.ProxyHandler({}), GitHubRedirect())
    with client.open(urllib.request.Request(url, headers={'User-Agent': 'kmreader-admin'}), timeout=8) as response:
        data = response.read(limit + 1)
        if len(data) > limit:
            raise ValueError('Oversized release')
        return json.loads(data)


def latest():
    release = github(f'https://api.github.com/repos/{REPO}/releases/tags/{TAG}', 2 * 1024**2)
    if release['tag_name'] != TAG or release['draft'] is not False or release['prerelease'] is not False:
        raise ValueError('Invalid release channel')
    revisions = []
    for asset in release['assets']:
        match = re.fullmatch(r'kmreader-admin-r([1-9][0-9]{0,8})\.json', asset['name'])
        if match and asset['state'] == 'uploaded':
            revisions.append(int(match[1]))
    return max(revisions)


def message(revision, digest):
    return f'KMReader-Admin-v1\n{revision}\n{digest}\n'.encode('ascii')


def bundled(root=ROOT):
    manifest = json.loads((root / 'release.json').read_bytes())
    return dict(manifest, source=base64.b64encode((root / 'server.py').read_bytes()).decode())


def verify(package, root=ROOT):
    if (not isinstance(package, dict) or set(package) != {'revision', 'sha256', 'source', 'signature'}
            or type(package['revision']) is not int or not 0 < package['revision'] < 10**9
            or not all(isinstance(package[k], str) for k in ('sha256', 'source', 'signature'))):
        raise ValueError('Invalid release')
    source = base64.b64decode(package['source'], validate=True)
    signature = base64.b64decode(package['signature'], validate=True)
    digest = hashlib.sha256(source).hexdigest()
    if len(signature) != 64 or len(source) > 380 * 1024 or digest != package['sha256']:
        raise ValueError('Invalid digest or size')
    with tempfile.TemporaryDirectory() as tmp:
        data, sig = Path(tmp) / 'data', Path(tmp) / 'signature'
        data.write_bytes(message(package['revision'], digest))
        sig.write_bytes(signature)
        check = subprocess.run([
            '/usr/bin/openssl', 'pkeyutl', '-verify', '-pubin', '-rawin',
            '-inkey', root / 'update-public.pem', '-in', data, '-sigfile', sig,
        ], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)
        if check.returncode:
            raise ValueError('Invalid signature')
    return source


def save(path, package):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as out:
        temporary = Path(out.name)
        try:
            out.write(json.dumps(package).encode())
            out.flush()
            os.fsync(out.fileno())
            os.replace(temporary, path)
        finally:
            temporary.unlink(missing_ok=True)


def probe(module, app):
    # Exercise the actual handler on an ephemeral loopback socket before activation.
    with module.Server(('127.0.0.1', 0), app) as test:
        test.timeout = 3
        thread = threading.Thread(target=test.handle_request, daemon=True)
        thread.start()
        connection = http.client.HTTPConnection(*test.server_address, timeout=3)
        try:
            connection.request('GET', '/v1/update')
            response = connection.getresponse()
            if response.status != 401 or not json.loads(response.read()).get('error'):
                raise OSError('Failed authentication self-test')
        finally:
            connection.close()
            thread.join(3)


class Updater:
    def __init__(self, config, root=ROOT):
        self.config, self.root = config, root
        folder = Path(config['state_directory']) / 'updates'
        folder.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.pending = folder / 'pending.json'
        self.trial = folder / 'trial.json'
        self.active = folder / 'active.json'
        self.previous = folder / 'previous.json'
        self.lock = threading.Lock()
        self.baseline = bundled(root)

    def prepare(self, package):
        source = verify(package, self.root)
        module = types.ModuleType('kmreader_admin')
        exec(compile(source, '<signed kmreader-admin>', 'exec'), module.__dict__)
        app = module.Application(self.config)
        app.access._read()
        probe(module, app)
        return module, app

    def start(self, port):
        # Consume a trial once. A crash before promotion leaves active.json intact.
        for path in (self.pending, self.active, self.previous, None):
            server = None
            try:
                if path is not None and not path.exists():
                    continue
                if path == self.pending:
                    self.pending.replace(self.trial)
                    package = json.loads(self.trial.read_bytes())
                    prior = json.loads(self.previous.read_bytes())
                    verify(prior, self.root)
                    if package['revision'] <= prior['revision']:
                        raise ValueError('Refusing downgrade')
                else:
                    package = self.baseline if path is None else json.loads(path.read_bytes())
                if path and package['revision'] <= self.baseline['revision']:
                    continue
                module, app = self.prepare(package)
                server = module.Server(('127.0.0.1', port), app)
                server.updater = self
                if path == self.pending:
                    self.trial.replace(self.active)
                self.current = package
                return server
            except Exception:
                if server is not None:
                    server.server_close()
                if path is None:
                    raise
                logging.warning('Cannot start %s, trying previous release', path.name)

    def status(self, check=False):
        result = {'managed': True, 'revision': self.current['revision']}
        if check:
            try:
                result['available'] = latest()
            except Exception:
                result['available'] = None
        return result

    def stage(self, server, revision):
        if not self.lock.acquire(blocking=False):
            raise RuntimeError('Update already running')
        held = 0
        try:
            if revision <= self.current['revision'] or revision != latest():
                raise RuntimeError('Recheck available version')
            package = github(f'https://github.com/{REPO}/releases/download/{TAG}/kmreader-admin-r{revision}.json',
                             512 * 1024)
            verify(package, self.root)
            if package['revision'] != revision:
                raise ValueError('Revision mismatch')
            # The update handler holds one slot. Reserve the rest until restart,
            # or leave the service running if a reader or upload is still active.
            for _ in range(server.workers - 1):
                if not server.slots.acquire(blocking=False):
                    raise RuntimeError('Busy')
                held += 1
            save(self.previous, self.current)
            save(self.pending, package)
        except Exception:
            for _ in range(held):
                server.slots.release()
            self.lock.release()
            raise


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--config', type=Path, required=True)
    parser.add_argument('--port', type=int, default=8788)
    args = parser.parse_args()
    if os.geteuid() == 0:
        parser.error('Run as an unprivileged service account')
    with Updater(json.loads(args.config.read_text())).start(args.port) as service:
        service.serve_forever(poll_interval=0.1)
    # Re-exec as the same unprivileged user, with no inherited request sockets.
    os.execv(sys.executable, [sys.executable, '-I', *sys.argv])

"""Exercise uploads and native admin operations on disposable real Komga 1.30.1."""
import argparse
import base64
import hashlib
import http.client
import http.server
import json
import os
from pathlib import Path
import secrets
import socket
import subprocess
import tempfile
import threading
import time
import urllib.error
import urllib.request
import zipfile

from tool.komga_admin.launcher import Updater
from tool.komga_smoke import png


class Proxy(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass
    def handle_request(self):
        path = self.path.removeprefix('/komga')
        upload = path.startswith('/kmreader-admin/')
        port = self.server.upload_port if upload else self.server.komga_port
        if upload:
            path = path.removeprefix('/kmreader-admin')
        connection = http.client.HTTPConnection('127.0.0.1', port, timeout=60)
        headers = {k: v for k, v in self.headers.items() if k.lower() not in ('host', 'connection')}
        connection.putrequest(self.command, path)
        for key, value in headers.items():
            connection.putheader(key, value)
        connection.endheaders()
        remaining = int(self.headers.get('Content-Length', 0))
        while remaining:
            block = self.rfile.read(min(65536, remaining))
            if not block:
                break
            connection.send(block); remaining -= len(block)
        response = connection.getresponse(); data = response.read()
        self.send_response(response.status)
        self.send_header('Content-Length', str(len(data)))
        self.send_header('Content-Type', response.getheader('Content-Type', 'application/json'))
        self.send_header('Connection', 'close'); self.end_headers(); self.wfile.write(data)
        connection.close(); self.close_connection = True
    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = handle_request


def start_gateway(binary, root, port, companion):
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        front = sock.getsockname()[1]
    config = f"""worker_processes 1;
error_log stderr warn;
pid nginx.pid;
events {{}}
http {{
    access_log off;
    client_body_temp_path body;
    proxy_temp_path proxy;
    fastcgi_temp_path fastcgi;
    uwsgi_temp_path uwsgi;
    scgi_temp_path scgi;
    server {{
        listen 127.0.0.1:{front};
"""
    for name in ('nginx-location.conf', 'nginx-client-gateway.conf'):
        snippet = (Path(__file__).parent / 'debian' / name).read_text()
        config += snippet.replace('127.0.0.1:8788', f'127.0.0.1:{companion}').replace(
            '127.0.0.1:25605', f'127.0.0.1:{port}')
    (root / 'nginx.conf').write_text(config + '\n} }\n')
    process = subprocess.Popen([binary.resolve(), '-p', root, '-c', 'nginx.conf',
                                '-g', 'daemon off;', '-e', 'stderr'])
    return process, f'http://127.0.0.1:{front}'


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--jar', type=Path, required=True)
    parser.add_argument('--nginx', type=Path)
    args = parser.parse_args()
    assert hashlib.file_digest(args.jar.open('rb'), 'sha256').hexdigest() == 'a443bc806800ccbecca84fa433bc8307230fc985984225fe00a85503077ed6d9', 'Expected Komga 1.30.1'
    with tempfile.TemporaryDirectory(prefix='komga-admin-live-') as temporary:
        root = Path(temporary); library = root/'library'
        fixture = root/'fixture.cbz'
        with zipfile.ZipFile(fixture, 'w') as archive:
            archive.writestr('001.png', png((255, 0, 0))); archive.writestr('002.png', png((0, 255, 0)))
        cover = root/'cover.png'; cover.write_bytes(png((0, 0, 255)))
        with socket.socket() as sock:
            sock.bind(('127.0.0.1', 0)); port = sock.getsockname()[1]
        auth = None
        def request(path, method='GET', body=None, extra=None):
            headers = dict(extra or {})
            if auth:
                headers['Authorization'] = auth
            if body is not None:
                body = json.dumps(body).encode(); headers['Content-Type'] = 'application/json'
            with urllib.request.urlopen(urllib.request.Request(f'http://127.0.0.1:{port}'+path, body, headers, method=method), timeout=60) as reply:
                data = reply.read(); return json.loads(data) if data else None
        uploads = frontend = gateway = None
        with (root/'komga.log').open('w') as log:
            process = subprocess.Popen(['java', '-Xmx768m', '-XX:ActiveProcessorCount=2', '-jar', str(args.jar.resolve()), '--server.address=127.0.0.1', f'--server.port={port}', f'--komga.config-dir={root / "config"}'], stdout=log, stderr=subprocess.STDOUT)
            try:
                deadline = time.monotonic()+180
                while True:
                    if process.poll() is not None:
                        raise RuntimeError('Disposable Komga exited')
                    try:
                        request('/api/v1/claim'); break
                    except OSError:
                        if time.monotonic() > deadline:
                            raise TimeoutError('Disposable Komga startup')
                        time.sleep(1)
                email = 'admin@example.invalid'; password = secrets.token_urlsafe(24)
                request('/api/v1/claim', 'POST', extra={'X-Komga-Email': email, 'X-Komga-Password': password})
                auth = 'Basic '+base64.b64encode(f'{email}:{password}'.encode()).decode()
                uploads = Updater({
                    'komga_url': f'http://127.0.0.1:{port}',
                    'state_directory': str(root/'journal'),
                    'enrollment_roots': [{'komga_root': str(root), 'path': str(root)}],
                    'client_gateway': args.nginx is not None,
                }).start(0)
                threading.Thread(target=uploads.serve_forever, daemon=True).start()
                if args.nginx:
                    gateway, url = start_gateway(args.nginx, root, port, uploads.server_port)
                else:
                    frontend = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Proxy)
                    frontend.upload_port = uploads.server_port
                    frontend.komga_port = port
                    threading.Thread(target=frontend.serve_forever, daemon=True).start()
                    url = f'http://127.0.0.1:{frontend.server_port}/komga'
                environment = dict(os.environ, KMREADER_KOMGA_ADMIN_TEST='1', KMREADER_ADMIN_URL=url,
                                   KMREADER_ADMIN_EMAIL=email, KMREADER_ADMIN_PASSWORD=password,
                                   KMREADER_ADMIN_ROOT=str(library), KMREADER_ADMIN_FIXTURE=str(fixture),
                                   KMREADER_ADMIN_COVER=str(cover))
                result = subprocess.run(['flutter', 'test', '--no-pub', 'test/live_komga_admin_test.dart', '--reporter', 'expanded'], env=environment)
                if result.returncode:
                    raise RuntimeError('Real Komga admin integration failed')
            except Exception:
                print((root/'komga.log').read_text()[-3000:]); raise
            finally:
                if gateway:
                    gateway.terminate()
                    gateway.wait(timeout=10)
                for server in (frontend, uploads):
                    if server:
                        server.shutdown(); server.server_close()
                process.terminate()
                try:
                    process.wait(timeout=15)
                except subprocess.TimeoutExpired:
                    process.kill(); process.wait()


if __name__ == '__main__':
    main()

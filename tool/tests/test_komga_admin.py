import hashlib
import io
from email.message import Message
import http.server
import json
from pathlib import Path
import tempfile
import socket
import threading
import unittest
import urllib.error
import urllib.request
import uuid
import sys

from tool.komga_admin.server import Application, Server, Failure


class Upstream(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        token = self.headers.get('X-API-Key')
        if token not in ('admin', 'other', 'reader', 'restricted'):
            self.send_error(401); return
        if self.path == '/api/v2/users/me':
            value = {'id': token, 'roles': ['USER'] if token == 'reader' or self.server.revoked else ['ADMIN']}
        elif self.path in ('/api/v1/books/private', '/api/v1/books/public'):
            value = {'id': self.path.split('/')[-1], 'name': 'Volume', 'libraryId': 'lib', 'seriesId': 's'}
        elif self.path in ('/api/v1/books/private/file', '/api/v1/books/public/file'):
            value = {'read': True}
        elif self.path.startswith('/api/v1/books?'):
            value = {'content': [{'id': key, 'name': key, 'seriesId': 's', 'libraryId': 'lib'}
                                 for key in ('private','public')], 'last': True}
        elif self.path == '/api/v2/users':
            value = self.server.users
        elif self.path in ('/api/v1/libraries', '/api/v1/libraries/lib'):
            value = {'id': 'lib', 'name': 'Synthetic library', 'root': str(self.server.root), 'scanCbx': True, 'scanPdf': True, 'scanEpub': True}
            if self.path == '/api/v1/libraries':
                value = [value, *self.server.extra]
        else:
            self.send_error(404); return
        body = json.dumps(value).encode()
        self.send_response(200); self.send_header('Content-Length', str(len(body))); self.end_headers(); self.wfile.write(body)

    def do_PATCH(self):
        if self.path != '/api/v2/users/reader' or self.server.fail_patch:
            self.send_error(503)
            return
        patch = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        shared = patch['sharedLibraries']
        self.server.users[1].update(sharedAllLibraries=shared['all'], sharedLibrariesIds=shared['libraryIds'],
                                    labelsExclude=patch['labelsExclude'])
        self.send_response(204)
        self.end_headers()

    def do_POST(self):
        if self.path.startswith('/api/v1/books/list'):
            self.rfile.read(int(self.headers['Content-Length']))
            self.path = '/api/v1/books?'
            self.do_GET()
            return
        if self.headers.get('X-API-Key') not in ('admin', 'other'):
            self.send_error(403); return
        self.rfile.read(int(self.headers.get('Content-Length', 0)))
        if self.path == '/api/v1/libraries/lib/scan':
            self.server.scans += 1
            self.send_response(503 if self.server.fail_scan else 202); self.end_headers()
        elif self.path == '/api/v1/filesystem':
            self.send_response(200); self.send_header('Content-Length', '2'); self.end_headers(); self.wfile.write(b'{}')
        else:
            self.send_error(404)


@unittest.skipUnless(sys.platform.startswith('linux'), 'Debian/Linux companion filesystem semantics')
class UploadTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(); self.root = Path(self.temp.name)
        library = self.root/'library'; library.mkdir()
        self.upstream = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Upstream)
        self.upstream.fail_patch = False
        self.upstream.users = [
            dict(id=uid, email=uid+'@example.invalid', roles=[role], sharedAllLibraries=True,
                 sharedLibrariesIds=[], labelsExclude=['existing'], labelsAllow=['family'])
            for uid, role in [('admin', 'ADMIN'), ('reader', 'USER')]
        ]
        self.upstream.extra = []
        self.upstream.root = library; self.upstream.scans = 0; self.upstream.fail_scan = False; self.upstream.revoked = False
        self.app = Application({'komga_url': f'http://127.0.0.1:{self.upstream.server_port}', 'state_directory': str(self.root/'state'), 'max_upload_bytes': 1024, 'libraries': {'lib': {'path': str(library)}}})
        self.server = Server(('127.0.0.1', 0), self.app)
        for server in (self.upstream, self.server):
            threading.Thread(target=server.serve_forever, daemon=True).start()
        self.identifier = str(uuid.uuid4()); self.data = b'PK\x03\x04synthetic comic'

    def tearDown(self):
        for server in (self.server, self.upstream):
            server.shutdown(); server.server_close()
        self.temp.cleanup()

    def request(self, path, method='GET', data=None, token='admin', extra=None):
        headers = {'X-API-Key': token, **(extra or {})}
        try:
            with urllib.request.urlopen(urllib.request.Request(f'http://127.0.0.1:{self.server.server_port}{path}', data, headers, method=method), timeout=5) as response:
                return response.status, json.load(response)
        except urllib.error.HTTPError as error:
            return error.code, json.load(error)

    def upload(self, filename='New.cbz', folder='Series', data=None, digest=None, token='admin'):
        data = self.data if data is None else data
        query = urllib.parse.urlencode({'library': 'lib', 'folder': folder, 'filename': filename})
        return self.request(f'/v1/uploads/{self.identifier}?{query}', 'PUT', data, token=token, extra={'X-Content-SHA256': digest or hashlib.sha256(data).hexdigest()})

    def test_upload_scan_idempotency_and_owner(self):
        status, receipt = self.upload()
        self.assertEqual(status, 200); self.assertTrue(receipt['scan_requested'])
        self.assertEqual((self.upstream.root/'Series/New.cbz').read_bytes(), self.data)
        self.assertEqual(self.upload()[0], 200); self.assertEqual(self.upstream.scans, 1)
        self.assertEqual(self.request('/v1/uploads/'+self.identifier, token='other')[0], 403)
        self.assertEqual(self.request('/v1/uploads/'+self.identifier)[1]['status'], 'uploaded')
        self.identifier = str(uuid.uuid4())
        self.assertEqual(self.upload()[0], 409)
        self.assertEqual((self.upstream.root/'Series/New.cbz').read_bytes(), self.data)

    def post_json(self, route, body, token='admin'):
        return self.request(route, 'POST', json.dumps(body).encode(), token=token,
                            extra={'Content-Type': 'application/json'})

    def test_folder_navigation_and_creation_scope(self):
        root = self.upstream.root
        (root/'Existing').mkdir()
        (root/'Synthetic.cbz').write_bytes(self.data)
        (root/'.hidden').mkdir()
        (root/'Alias').symlink_to(root/'Existing')
        self.assertEqual(self.request('/v1/libraries/lib/folders'), (200, {
            'folders': ['Existing'], 'next': None,
        }))
        route = '/v1/libraries/lib/folders'
        self.assertEqual(self.post_json(route, {'parent': 'Existing', 'name': 'Volumes'}),
                         (201, {'folder': 'Existing/Volumes'}))
        self.assertTrue((root/'Existing/Volumes').is_dir())
        self.assertEqual(self.post_json(route, {'parent': 'Existing', 'name': 'Volumes'})[0], 409)
        self.assertEqual(self.post_json(route, {'parent': 'Existing', 'name': '../outside'})[0], 400)
        self.assertEqual(self.post_json(route, {'parent': '', 'name': 'Reader'}, token='reader')[0], 403)
        self.assertEqual(self.request(route+'?parent=Alias')[0], 503)
        self.assertEqual(self.request(route+'?parent=Existing')[1]['folders'], ['Volumes'])

    def test_personal_policy_is_scoped_and_survives_restart(self):
        path = '/v1/me/locks'
        defaults = {'blur': True, 'maskTitle': False, 'hide': False}
        item = {'kind': 'books', 'id': 'private', 'name': 'Sample', 'appearance': dict(defaults, hide=True)}
        self.assertEqual(self.request(path, token='bad')[0], 401)
        self.assertEqual(self.post_json(path, {'owner':'admin','changes':{}}, token='reader')[0], 400)
        self.assertEqual(self.post_json(path, {'changes':{'books:private':dict(item,mode='free')}},token='reader')[0],400)
        status, response = self.post_json(path, {'changes':{'books:private':item,'defaults':defaults}}, token='reader')
        self.assertEqual((status, response['owner']), (200,'reader'))
        self.assertEqual(self.request(path)[1]['rules'], {})
        self.assertNotIn('personal', self.request('/v1/access')[1])
        self.server.app = Application({'komga_url':self.app.base, 'state_directory':str(self.root/'state')})
        current = self.request(path,token='reader')[1]
        self.assertEqual(current['rules']['books:private'], item)
        self.assertEqual(current['defaults'], defaults)
        self.assertEqual(self.post_json(path, {'changes':{'books:private':None}},token='reader')[1]['rules'],{})

    def test_policy_exceptions_original_and_port(self):
        path = '/v1/me/locks'
        self.app.gateway = True
        def apply(mode, exceptions):
            rev = self.request('/v1/access')[1]['revision']
            return self.post_json('/v1/access', dict(action='protect',revision=rev,kind='books',id='private',
                                                     mode=mode,exceptions=exceptions))[0]
        def check(name, session='', token='reader'):
            return self.request('/internal/check', token=token, extra={
                'X-Original-Method':'GET', 'X-Original-URI':'/api/v1/books/'+name+'/file',
                'User-Agent':'KMReader-Porting', 'X-KMReader-Session':session})[0]
        self.assertEqual(apply('lock', {'unknown':'free'}),400)
        self.assertEqual(apply('lock', {}),200)
        result = self.request(path,token='reader')[1]
        self.assertNotIn('name', result['managed']['books:private'])
        session = result['session']
        self.assertEqual(check('private'),403)
        self.assertEqual(check('public'),200)
        self.assertEqual(check('private',session),200)
        self.assertEqual(check('private',session,'admin'),403)
        self.assertEqual(apply('lock',{'reader':'hide'}),200)
        self.assertEqual(check('private',session),403)
        fresh = self.request(path,token='reader')[1]
        self.assertEqual(check('private',fresh['session']),403)
        self.assertEqual(apply('lock',{'reader':'free'}),200)
        self.assertEqual(check('private'),200)
        self.assertEqual(check('private',token='admin'),403)
        self.assertEqual(apply('free',{'reader':'lock'}),200)
        self.assertEqual(check('private'),403)
        self.assertEqual(check('private',token='admin'),200)

    def test_hidden_library_projection_can_be_replaced_by_lock(self):
        self.app.gateway = True
        def apply(mode):
            rev = self.request('/v1/access')[1]['revision']
            return self.post_json('/v1/access', dict(action='protect',revision=rev,kind='libraries',id='lib',
                                                     mode=mode,exceptions={}))[0]
        self.assertEqual(apply('hide'),200)
        self.assertFalse(self.upstream.users[1]['sharedAllLibraries'])
        self.assertEqual(apply('lock'),200)
        self.assertTrue(self.upstream.users[1]['sharedAllLibraries'])
        result = self.request('/internal/catalog', token='reader',extra={
            'X-Original-Method':'GET', 'X-Original-URI':'/api/v1/books?size=5'})[1]
        self.assertEqual(result['content'],[])

    def test_account_admin_and_version_guards(self):
        for token in ('reader', 'restricted'):
            self.assertEqual(self.request('/v1/access', token=token)[0], 403)
            self.assertEqual(self.post_json('/v1/access', {}, token=token)[0], 403)
        snapshot = self.request('/v1/access')[1]
        for action in ('update', 'delete'):
            status, _ = self.post_json('/v1/access', dict(
                action=action, revision=snapshot['revision'], id='admin'))
            self.assertEqual(status, 403)
        self.upstream.users[1]['labelsExclude'].append('other')
        self.assertEqual(self.post_json('/v1/access', {
            'action': 'delete', 'id': 'reader', 'revision': snapshot['revision'],
        })[0], 409)
        self.assertEqual(len(self.upstream.users), 2)

    def test_access_recovery_and_native_restrictions(self):
        self.upstream.extra = [{'id': 'second', 'name': 'Second'}]
        user = self.upstream.users[1]
        user.update(sharedAllLibraries=False, sharedLibrariesIds=['lib'])
        def apply(action, **fields):
            revision = self.request('/v1/access')[1]['revision']
            return self.post_json('/v1/access', dict(action=action, revision=revision, **fields))[0]
        self.upstream.fail_patch = True
        self.assertEqual(apply('protect', kind='libraries', id='lib'), 502)
        self.assertTrue(self.request('/v1/access')[1]['pending'])
        self.server.app = Application({'komga_url': self.app.base, 'state_directory': str(self.root/'state')})
        self.upstream.fail_patch = False
        self.assertEqual(apply('sync'), 200)
        self.assertFalse(user['sharedAllLibraries'])
        self.assertEqual(user['sharedLibrariesIds'], [])
        self.assertFalse(self.request('/v1/access')[1]['pending'])
        self.assertEqual(apply('remove', key='libraries:lib'), 200)
        self.assertFalse(user['sharedAllLibraries'])
        self.assertEqual(user['sharedLibrariesIds'], ['lib'])
        self.assertEqual(user['labelsExclude'], ['existing'])
        self.assertEqual(user['labelsAllow'], ['family'])
        self.assertNotIn('@', self.app.access.path.read_text())

    def test_partial_grants_survive_restarts_and_drift_never_expands_sharing(self):
        self.upstream.extra = [{'id': 'second', 'name': 'Second'}]
        user = self.upstream.users[1]
        def apply(action, **fields):
            revision = self.request('/v1/access')[1]['revision']
            return self.post_json('/v1/access', dict(action=action, revision=revision, **fields))[0]
        self.assertEqual(apply('protect', kind='libraries', id='lib'), 200)
        self.assertEqual(user['sharedLibrariesIds'], ['second'])
        patch = dict(id='reader', roles=['USER'], allLibraries=True)
        self.assertEqual(apply('update', **patch, grants=['libraries:missing']), 400)
        self.assertEqual(apply('update', **patch, grants=['libraries:lib']), 200)
        self.assertTrue(user['sharedAllLibraries'])
        self.server.app = Application({'komga_url': self.app.base, 'state_directory': str(self.root/'state')})
        self.assertEqual(apply('sync'), 200)
        self.assertTrue(user['sharedAllLibraries'])
        user.update(sharedAllLibraries=False, sharedLibrariesIds=['second'])
        self.assertEqual(apply('remove', key='libraries:lib'), 200)
        self.assertFalse(user['sharedAllLibraries'])
        self.assertEqual(user['sharedLibrariesIds'], ['second'])

    def test_discovery_uses_live_catalog_and_remapped_parent_without_registration(self):
        self.server.app = Application({
            'komga_url': self.app.base, 'state_directory': str(self.root/'state'),
            'enrollment_roots': [{'komga_root': '/books', 'path': str(self.root/'library')}],
        })
        self.upstream.root = Path('/books/New')
        self.upstream.extra = [{'id': 'outside', 'name': 'Private', 'root': '/books2/New'}]
        dto = self.request('/v1/libraries')[1]
        self.assertEqual(dto['libraries'], [])
        self.assertEqual(dto['capabilities']['library_roots'], ['/books'])
        self.assertFalse((self.root/'library/New').exists())
        (self.root/'library/New').mkdir()
        self.assertEqual(self.request('/v1/libraries')[1]['libraries'], [
            {'id': 'lib', 'name': 'Synthetic library'},
        ])
        self.assertEqual(self.upload()[0], 200)
        self.assertEqual((self.root/'library/New/Series/New.cbz').read_bytes(), self.data)
        self.assertFalse(self.server.app.enrollments.exists())
        self.upstream.root = Path('/books2/New')
        self.assertEqual(self.request('/v1/libraries/lib/folders')[0], 403)
        self.assertEqual(self.request('/v1/libraries')[1]['libraries'], [])

    def test_library_folder_creation_is_scoped_and_repeatable(self):
        route = '/v1/library-folders'
        data = {'root': '/books/Publisher/New'}
        self.assertEqual(self.post_json(route, data)[0], 403)
        self.app.enrollment_roots = [(Path('/books'), self.root/'library')]
        for token in ('reader', 'restricted'):
            self.assertEqual(self.post_json(route, data, token=token)[0], 403)
        self.assertFalse((self.root/'library/Publisher').exists())
        for _ in range(2):
            self.assertEqual(self.post_json(route, data), (200, data))
        self.assertTrue((self.root/'library/Publisher/New').is_dir())
        (self.root/'library/Alias').symlink_to(self.root)
        for path in ('/books/../Other', '/books2/Other', '/books/Alias/Other',
                     '/books/.hidden', '/books', 'relative', None, '/books/'+'a/'*16+'b'):
            self.assertIn(self.post_json(route, {'root': path})[0], (400, 403))
        self.assertFalse((self.root/'Other').exists())

    def test_explicit_configuration_does_not_authorize_siblings(self):
        self.upstream.extra = [{'id': 'other', 'name': 'Other', 'root': str(self.root)}]
        dto = self.request('/v1/libraries')[1]
        self.assertFalse(dto['capabilities']['automatic_libraries'])
        self.assertEqual([item['id'] for item in dto['libraries']], ['lib'])
        self.assertEqual(self.request('/v1/libraries/other/folders')[0], 403)

    def test_explicit_enrollment_persists_and_rechecks_authorized_root(self):
        library = self.upstream.root
        config = {
            'komga_url': self.app.base,
            'state_directory': str(self.root/'dynamic-state'),
            'enrollment_roots': [{'komga_root': str(self.root), 'path': str(self.root)}],
        }
        self.server.app = Application(config)
        enroll = '/v1/libraries/lib/enroll'
        self.assertEqual(self.request('/v1/libraries')[1]['libraries'][0]['id'], 'lib')
        self.assertFalse(self.server.app.enrollments.exists())
        self.assertEqual(self.request(enroll, 'POST', token='reader')[0], 403)
        self.assertEqual(self.request(enroll, 'POST')[1]['id'], 'lib')
        self.server.app = Application(config)
        self.assertEqual(self.request('/v1/libraries')[1]['libraries'][0]['id'], 'lib')
        self.upstream.root = library/'Different'
        self.assertEqual(self.request('/v1/libraries/lib/folders')[0], 409)
        self.upstream.root = Path('/unauthorized-root')
        self.assertEqual(self.request(enroll, 'POST')[0], 403)
        self.upstream.root = self.root/'Alias'
        self.upstream.root.symlink_to(library)
        self.assertEqual(self.request(enroll, 'POST')[0], 403)

    def test_batch_scan_is_single_and_only_accepts_owned_receipts(self):
        ids = [str(uuid.uuid4()) for _ in range(2)]
        for i, identifier in enumerate(ids):
            query = urllib.parse.urlencode({
                'library': 'lib', 'folder': 'Series',
                'filename': f'{i}.cbz', 'defer_scan': '1',
            })
            status, receipt = self.request(f'/v1/uploads/{identifier}?{query}', 'PUT', self.data,
                                           extra={'X-Content-SHA256': hashlib.sha256(self.data).hexdigest()})
            self.assertEqual(status, 200)
            self.assertFalse(receipt['scan_requested'])
        self.assertEqual(self.upstream.scans, 0)
        route = '/v1/libraries/lib/scan'
        self.assertEqual(self.post_json(route, {'uploads': ids}, token='other')[0], 403)
        for _ in range(2):
            self.assertEqual(self.post_json(route, {'uploads': ids}), (200, {'scan_requested': True}))
        self.assertEqual(self.upstream.scans, 1)

    def test_permissions_and_token_effective_role(self):
        for token, expected in [('invalid', 401), ('reader', 403), ('restricted', 403)]:
            self.assertEqual(self.upload(token=token)[0], expected)
        self.assertEqual(list(self.upstream.root.iterdir()), [])

    def test_paths_symlinks_digest_and_size(self):
        for folder, filename in [('../escape', 'x.cbz'), ('Series', '../x.cbz'), ('Series', '/x.cbz'), ('Series', '.hidden.cbz')]:
            self.assertEqual(self.upload(folder=folder, filename=filename)[0], 400)
        outside = self.root/'outside'; outside.mkdir(); (self.upstream.root/'Linked').symlink_to(outside)
        self.assertEqual(self.upload(folder='Linked')[0], 503)
        self.assertEqual(list(outside.iterdir()), [])
        self.assertEqual(self.upload(digest='0'*64)[0], 422)
        self.assertFalse((self.upstream.root/'Series/New.cbz').exists())
        self.identifier = str(uuid.uuid4())
        self.assertEqual(self.upload(data=b'x'*1025)[0], 413)
        self.assertEqual(self.upload(data=b'not a zip')[0], 415)
        self.identifier = str(uuid.uuid4())
        self.assertEqual(self.upload()[0], 200)

    def test_scan_failure_retains_file_and_can_rescan(self):
        self.upstream.fail_scan = True
        status, receipt = self.upload(); self.assertEqual(status, 200); self.assertFalse(receipt['scan_requested'])
        self.upstream.fail_scan = False
        status, receipt = self.request('/v1/uploads/'+self.identifier+'/scan', 'POST', b'')
        self.assertEqual(status, 200); self.assertTrue(receipt['scan_requested'])
        self.assertEqual((self.upstream.root/'Series/New.cbz').read_bytes(), self.data)

    def test_recovery_after_published_inode_before_journal_commit(self):
        self.upload()
        record = self.app.receipt(self.identifier, 'admin')
        target = self.upstream.root/'Series/New.cbz'; part = target.parent/('.'+self.identifier+'.part')
        part.hardlink_to(target); record['status'] = 'staged'; self.app.save(self.identifier, record)
        self.assertEqual(self.upload()[0], 200)
        self.assertFalse(part.exists()); self.assertEqual(target.read_bytes(), self.data)

    def test_interrupted_body_never_publishes_and_same_operation_can_retry(self):
        query = urllib.parse.urlencode({'library': 'lib', 'folder': 'Series', 'filename': 'New.cbz'})
        headers = (f'PUT /v1/uploads/{self.identifier}?{query} HTTP/1.0\r\n'
                   f'X-API-Key: admin\r\nContent-Length: {len(self.data)}\r\n'
                   f'X-Content-SHA256: {hashlib.sha256(self.data).hexdigest()}\r\n\r\n').encode()
        with socket.create_connection(self.server.server_address, timeout=5) as connection:
            connection.sendall(headers+self.data[:5]); connection.shutdown(socket.SHUT_WR)
            self.assertIn(b'400', connection.recv(4096).split(b'\r\n')[0])
        self.assertFalse((self.upstream.root/'Series/New.cbz').exists())
        self.assertEqual(list((self.upstream.root/'Series').glob('*.part')), [])
        self.assertEqual(self.upload()[0], 200)

    def test_discovered_library_moved_during_transfer_cannot_publish(self):
        self.app.libraries = {}
        self.app.enrollment_roots = [(Path('/books'), self.root)]
        self.upstream.root = Path('/books/library')
        (self.root/'moved/Series').mkdir(parents=True)
        auth, owner = self.app.authorize({'X-API-Key': 'admin'})
        upstream = self.upstream

        class MovingStream(io.BytesIO):
            def read(self, count=-1):
                upstream.root = Path('/books/moved')
                return super().read(count)

        headers = Message()
        headers['Content-Length'] = str(len(self.data))
        headers['X-Content-SHA256'] = hashlib.sha256(self.data).hexdigest()
        fields = {'library': 'lib', 'folder': 'Series', 'filename': 'New.cbz'}
        with self.assertRaises(Failure) as result:
            self.app.upload(self.identifier, owner, auth, fields, headers, MovingStream(self.data))
        self.assertEqual(result.exception.status, 409)
        for folder in ('library', 'moved'):
            self.assertEqual(list((self.root/folder/'Series').iterdir()), [])

    def test_role_revoked_during_transfer_cannot_publish(self):
        auth, owner = self.app.authorize({'X-API-Key': 'admin'})
        upstream = self.upstream
        class RevokingStream(io.BytesIO):
            def read(self, count=-1):
                data = super().read(count)
                upstream.revoked = True
                return data
        headers = Message(); headers['Content-Length'] = str(len(self.data))
        headers['X-Content-SHA256'] = hashlib.sha256(self.data).hexdigest()
        with self.assertRaises(Failure) as result:
            self.app.upload(self.identifier, owner, auth, {'library': 'lib', 'folder': 'Series', 'filename': 'New.cbz'}, headers, RevokingStream(self.data))
        self.assertEqual(result.exception.status, 403)
        self.assertFalse((self.upstream.root/'Series/New.cbz').exists())
        self.assertEqual(list((self.upstream.root/'Series').glob('*.part')), [])

    def test_nested_series_and_symlink_in_intermediate_directory(self):
        self.assertEqual(self.upload(folder='Publisher/Series')[0], 200)
        self.assertEqual((self.upstream.root/'Publisher/Series/New.cbz').read_bytes(), self.data)
        outside = self.root/'external'; outside.mkdir()
        (self.upstream.root/'Publisher/Linked').symlink_to(outside)
        self.identifier = str(uuid.uuid4())
        self.assertEqual(self.upload(folder='Publisher/Linked/Subseries')[0], 503)
        self.assertEqual(list(outside.iterdir()), [])

    def test_library_root_mismatch(self):
        self.app.libraries['lib']['komga_root'] = '/wrong'
        self.assertEqual(self.upload()[0], 409)
        self.assertEqual(list(self.upstream.root.iterdir()), [])


if __name__ == '__main__':
    unittest.main()

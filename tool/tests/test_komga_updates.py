import base64
import hashlib
import json
import subprocess
import threading
import unittest
from unittest.mock import patch

from tool.komga_admin import launcher, sign_release
from tool.tests import test_komga_admin as fixtures


class ReleaseTest(unittest.TestCase):
    def test_bundled_signature_matches_service(self):
        self.assertEqual(launcher.verify(launcher.bundled()), (launcher.ROOT / 'server.py').read_bytes())


class UpdateTest(unittest.TestCase):
    request = fixtures.UploadTest.request
    post_json = fixtures.UploadTest.post_json
    endpoint = '/v1/update'

    def setUp(self):
        fixtures.UploadTest.setUp(self)
        self.addCleanup(fixtures.UploadTest.tearDown, self)
        self.key = self.root / 'test.pem'
        subprocess.run(['openssl', 'genpkey', '-algorithm', 'ED25519', '-out', self.key], check=True)
        subprocess.run(['openssl', 'pkey', '-in', self.key, '-pubout', '-out',
                        self.root / 'update-public.pem'], check=True)
        self.config = {'komga_url': self.app.base, 'state_directory': str(self.app.state)}
        self.source = (launcher.ROOT / 'server.py').read_bytes()
        self.release(1)
        self.updater = launcher.Updater(self.config, self.root)

    def release(self, revision, suffix=b''):
        (self.root / 'server.py').write_bytes(self.source + suffix)
        sign_release.sign(self.root, self.key, revision)
        return launcher.bundled(self.root)

    def publish(self, revision, suffix=b''):
        self.package = self.release(revision, suffix)
        self.revision = revision
        # The installed bootstrap remains immutable while new assets appear.
        (self.root / 'server.py').write_bytes(self.source)
        manifest = dict(self.updater.baseline)
        del manifest['source']
        (self.root / 'release.json').write_text(json.dumps(manifest))

    def github(self, url, limit):
        if url == 'https://api.github.com/repos/LeValue/KMReader-Porting/releases/tags/kmreader-admin':
            return dict(tag_name='kmreader-admin', draft=False, prerelease=False, assets=[
                dict(name='kmreader-admin-r999.json', state='open'),
                dict(name='kmreader-update.json', state='uploaded'),
                dict(name=f'kmreader-admin-r{self.revision}.json', state='uploaded',
                     browser_download_url='https://example.invalid/ignored'),
            ])
        self.assertEqual(limit, 512 * 1024)
        self.assertEqual(url, 'https://github.com/LeValue/KMReader-Porting/releases/download/'
                              f'kmreader-admin/kmreader-admin-r{self.revision}.json')
        return self.package

    def restart(self):
        self.server.shutdown()
        self.server.server_close()
        self.updater = launcher.Updater(self.config, self.root)
        self.server = self.updater.start(0)
        threading.Thread(target=self.server.serve_forever, args=(0.02,), daemon=True).start()
        return self.request(self.endpoint)[1]['revision']

    def test_permissions_integrity_and_busy_service(self):
        path = self.endpoint
        self.assertEqual(self.request(path), (200, {'managed': False}))
        self.assertEqual(self.post_json(path, {})[0], 409)
        self.restart()
        for token, code in [('reader', 403), ('restricted', 403), ('bad', 401)]:
            self.assertEqual(self.request(path, token=token)[0], code)
            self.assertEqual(self.post_json(path, {'revision': 2}, token=token)[0], code)
        for body in [{'revision': True}, {'revision': 2, 'url': 'https://example.invalid/'}, {'source': ''}]:
            self.assertEqual(self.post_json(path, body)[0], 400)
        with patch.object(launcher, 'github', side_effect=OSError):
            self.assertIsNone(self.request(path + '?check=1')[1]['available'])
            self.assertEqual(self.post_json(path, {'revision': 2})[0], 503)
        self.publish(2)
        tampered = self.source + b'\n# changed'
        with patch.object(launcher, 'github', self.github):
            self.assertEqual(self.request(path+'?check=1')[1]['available'], 2)
            for change in [
                {'revision': 3}, {'signature': 'x'},
                {'source': base64.b64encode(tampered).decode(), 'sha256': hashlib.sha256(tampered).hexdigest()},
            ]:
                with patch.dict(self.package, change):
                    self.assertEqual(self.post_json(path, {'revision': 2})[0], 400)
            with self.server.slots:
                self.assertEqual(self.post_json(path, {'revision': 2})[0], 409)
            self.assertEqual(self.post_json(path, {'revision': 3})[0], 409)
        self.assertFalse(self.updater.pending.exists())
        self.assertEqual(self.request(path)[1]['revision'], 1)

    def test_restart_promotes_only_a_healthy_signed_release(self):
        self.assertEqual(self.restart(), 1)
        state = self.server.app.access.path
        state.write_text('{"rules": {}, "accounts": {}}')
        with patch.object(launcher, 'github', self.github):
            self.publish(2, b'\nApplication.marker = 2\n')
            self.assertEqual(self.post_json(self.endpoint, {'revision': 2}), (202, {'restarting': True}))
            self.assertEqual(self.restart(), 2)
            self.assertEqual(self.server.app.marker, 2)
            for old in (1, 2):
                self.assertEqual(self.post_json(self.endpoint, {'revision': old})[0], 409)
            self.publish(3, b'\nraise Exception("initialization failed")\n')
            self.assertEqual(self.post_json(self.endpoint, {'revision': 3})[0], 202)
            self.assertEqual(self.restart(), 2)
            self.publish(4)
            self.assertEqual(self.post_json(self.endpoint, {'revision': 4})[0], 202)
            self.assertEqual(self.restart(), 4)
        self.updater.active.write_text('broken')
        self.assertEqual(self.restart(), 2)
        self.updater.previous.write_text('broken')
        self.assertEqual(self.restart(), 1)
        self.assertEqual(state.read_text(), '{"rules": {}, "accounts": {}}')

"""KMReader upload companion. Python 3.11+, no external dependencies."""
import argparse
import ctypes
import errno
import hashlib
from heapq import nsmallest
import http.server
import json
import logging
import os
from pathlib import Path
import re
import secrets
import time
import socket
import threading
import urllib.error
import urllib.parse
import urllib.request
import uuid


class Failure(Exception):
    def __init__(self, status, message):
        self.status, self.message = status, message


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def component(value):
    if not isinstance(value, str) or not value.strip() or value.startswith('.') or any(c in value for c in '/\\\x00') or any(ord(c) < 32 for c in value) or len(value.encode()) > 240:
        raise Failure(400, 'Invalid folder or filename')
    return value


def folder_components(value):
    if not isinstance(value, str) or len(value.encode()) > 1024:
        raise Failure(400, 'Invalid folder or filename')
    parts = value.split('/')
    if len(parts) > 16:
        raise Failure(400, 'Invalid folder or filename')
    return [component(part) for part in parts]


def publish(directory, source, destination):
    """Atomic Linux rename with NOREPLACE; hard-link fallback never overwrites."""
    libc = ctypes.CDLL(None, use_errno=True)
    rename = getattr(libc, 'renameat2', None)
    if rename is not None:
        rename.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
        rename.restype = ctypes.c_int
        if rename(directory, os.fsencode(source), directory, os.fsencode(destination), 1) == 0:
            return
        code = ctypes.get_errno()
        if code not in (errno.ENOSYS, errno.EINVAL, errno.EOPNOTSUPP):
            raise OSError(code, 'Atomic publication failed')
    os.link(source, destination, src_dir_fd=directory, dst_dir_fd=directory, follow_symlinks=False)
    os.unlink(source, dir_fd=directory)


class ClientSessions:
    """Short-lived capability for clients that participate in policy sync."""

    def __init__(self):
        self.tokens = {}
        self.lock = threading.Lock()

    @staticmethod
    def binding(auth, uid, policies):
        data = [auth, uid, policies['rules'], policies['managed'], policies.get('defaults')]
        return hashlib.sha256(json.dumps(data, sort_keys=True).encode()).digest()

    def issue(self, auth, uid, policies):
        token = secrets.token_urlsafe(32)
        now = time.monotonic()
        with self.lock:
            self.tokens = {t: v for t, v in self.tokens.items() if v[0] > now}
            if len(self.tokens) >= 4096:
                self.tokens.pop(next(iter(self.tokens)))
            self.tokens[token] = (now + 300, self.binding(auth, uid, policies))
        return token

    def accepts(self, token, auth, uid, policies):
        with self.lock:
            found = self.tokens.get(token)
        return bool(found and found[0] > time.monotonic() and
                    found[1] == self.binding(auth, uid, policies))


class CatalogFilter:
    """Deny unrecognised routes when a restricted catalog is active."""

    def __init__(self, blocked, rules):
        self.blocked = blocked
        self.libraries = any(k.startswith('libraries:') for k in blocked)
        self.series = any(k.startswith('series:') for k in blocked)
        self.masked_covers = {rules[k].get('seriesId') for k in blocked if k.startswith('books:')}

    def visible(self, kind, row):
        if not isinstance(row, dict) or not row.get('id') or kind + ':' + row['id'] in self.blocked:
            return False
        if kind != 'libraries' and self.libraries:
            if not row.get('libraryId') or 'libraries:' + row['libraryId'] in self.blocked:
                return False
        if kind == 'books' and self.series:
            if not row.get('seriesId') or 'series:' + row['seriesId'] in self.blocked:
                return False
        return True

    def clean(self, kind, data):
        if isinstance(data, list):
            return [r for r in data if self.visible(kind, r)]
        if isinstance(data, dict) and isinstance(data.get('content'), list):
            rows = self.clean(kind, data['content'])
            return dict(data, content=rows, numberOfElements=len(rows), empty=not rows)
        if self.visible(kind, data):
            return data
        raise Failure(404, 'Unavailable')

    def check(self, app, auth, path, method):
        if re.fullmatch(r'/api/v2/users/me(?:/api-keys(?:/[\w-]+)?)?', path):
            return None
        if method in ('GET', 'HEAD', 'POST'):
            listing = re.fullmatch(r'/api/v1/(libraries|series|books)(?:/(?:list|new|updated|ondeck|latest|duplicates))?', path)
            if listing and (method != 'POST' or path.endswith('/list')):
                return listing[1]
        direct = re.fullmatch(r'/api/v1/(libraries|series|books)/([\w-]+)(/.*)?', path)
        if not direct:
            raise Failure(403, 'Restricted catalog')
        kind, identifier, tail = direct.groups()
        if kind + ':' + identifier in self.blocked:
            raise Failure(403, 'Restricted item')
        if not tail and method in ('GET', 'HEAD'):
            return kind
        if kind == 'series' and tail == '/books' and method == 'GET':
            return 'books'
        if kind == 'books' and tail in ('/previous', '/next') and method == 'GET':
            return 'books'
        if kind == 'books' and tail:
            read = re.fullmatch(r'/(?:file|thumbnail|pages(?:/\d+(?:/thumbnail)?)?|manifest|positions|resources/[^?#]+)', tail)
            if ((method in ('GET', 'HEAD') and read) or
                    (tail in ('/read-progress', '/progression') and method in ('GET','PUT','PATCH','DELETE'))):
                if not self.series and not self.libraries:
                    return None
                book = app.request(auth, '/api/v1/books/' + identifier)
                if self.visible('books', book):
                    return None
        if (kind == 'series' and tail == '/thumbnail' and method in ('GET', 'HEAD')
                and None not in self.masked_covers and identifier not in self.masked_covers):
            if self.visible('series', app.request(auth, '/api/v1/series/' + identifier)):
                return None
        raise Failure(403, 'Restricted catalog')


class AccountAccess:
    """Project protected libraries and series onto Komga's own reader ACLs."""

    prefix = 'kmreader-private-'
    roles = {'USER', 'ADMIN', 'FILE_DOWNLOAD', 'PAGE_STREAMING', 'KOBO_SYNC', 'KOREADER_SYNC'}

    def __init__(self, app):
        self.app = app
        self.path = app.state / 'account-access.json'
        self.lock = threading.Lock()

    @staticmethod
    def _sharing(user):
        return {'all': user['sharedAllLibraries'], 'libraryIds': sorted(user['sharedLibrariesIds'])}

    @staticmethod
    def _ids(values, valid):
        if not isinstance(values, list) or not all(isinstance(v, str) and v in valid for v in values):
            raise Failure(400, 'Invalid access selection')
        return sorted(set(values))

    modes = ('free', 'lock', 'hide')

    @staticmethod
    def effective(rule, uid, grants, key, admin=False):
        if 'mode' in rule:
            return rule.get('exceptions', {}).get(uid, rule['mode'])
        if grants == '*' or key in grants or admin:
            return 'free'
        return rule.get('mode', 'hide')

    def _read(self):
        return json.loads(self.path.read_text()) if self.path.exists() else {'rules': {}, 'accounts': {}}

    def _policy(self, user, state):
        uid = user['id']
        grants = state['accounts'].get(uid, {}).get('grants', [])
        personal = state.get('personal', {}).get(uid, {})
        managed, exceptions = {}, set()
        for key, rule in state['rules'].items():
            mode = self.effective(rule, uid, grants, key, 'ADMIN' in user['roles'])
            if mode != 'free':
                # Never send other users, sharing labels or a hidden title to a reader.
                managed[key] = dict(kind=rule['kind'], id=rule['id'], mode=mode)
            elif (rule.get('exceptions', {}).get(uid) == 'free' or
                  ('mode' not in rule and (grants == '*' or key in grants))):
                exceptions.add(key)
        return personal, managed, exceptions

    @staticmethod
    def _appearance(value):
        if not isinstance(value, dict) or any(type(value.get(k)) is not bool for k in ('blur', 'maskTitle', 'hide')):
            raise Failure(400, 'Invalid visibility')
        return {k: value[k] for k in ('blur', 'maskTitle', 'hide')}

    def personal(self, user, auth, body):
        uid = user['id']
        with self.lock:
            state = self._read()
            if body is not None:
                if set(body) != {'changes'} or not isinstance(body['changes'], dict) or len(body['changes']) > 64:
                    raise Failure(400, 'Invalid changes')
                data = state.setdefault('personal', {}).setdefault(uid, {'rules': {}})
                for key, value in body['changes'].items():
                    if key == 'defaults':
                        data[key] = self._appearance(value)
                        continue
                    if not re.fullmatch(r'(libraries|books|series):[\w-]{1,120}', key):
                        raise Failure(400, 'Invalid content identifier')
                    if value is None:
                        data['rules'].pop(key, None)
                        continue
                    if not isinstance(value, dict) or set(value) - {'kind','id','name','libraryId','seriesId','appearance'}:
                        raise Failure(400, 'Invalid personal rule')
                    kind, identifier = key.split(':')
                    if value.get('id') != identifier or value.get('kind') != kind:
                        raise Failure(400, 'Invalid target')
                    rule = dict(kind=kind, id=identifier)
                    for field in ('name', 'libraryId', 'seriesId'):
                        if field in value:
                            if not isinstance(value[field], str) or len(value[field]) > 1024:
                                raise Failure(400, 'Invalid field')
                            rule[field] = value[field]
                    if 'appearance' in value:
                        rule['appearance'] = self._appearance(value['appearance'])
                    data['rules'][key] = rule
                if len(data['rules']) > 5000:
                    raise Failure(400, 'Too many rules')
                self.app._save_json(self.path, state)
            personal, managed, _ = self._policy(user, state)
            result = dict(owner=uid, rules=personal.get('rules', {}), managed=managed,
                          defaults=personal.get('defaults'), gateway=self.app.gateway)
            if self.app.gateway:
                result['session'] = self.app.sessions.issue(auth, uid, result)
            return result

    def _project(self, user, base, allowed, state, libraries):
        rules = state['rules']
        denied = [r for key, r in rules.items() if 'ADMIN' not in user.get('roles', [])
                  and self.effective(r, user.get('id'), allowed, key) == 'hide']
        blocked = {r['id'] for r in denied if r['kind'] == 'libraries'}
        sharing = base
        if blocked:
            ids = set(libraries) if base['all'] else set(base['libraryIds'])
            sharing = {'all': False, 'libraryIds': sorted(ids - blocked)}
        managed = {r['label'] for r in rules.values() if r['kind'] == 'series'}
        labels = set(user['labelsExclude']) - managed - set(state.get('retired', []))
        labels.update(r['label'] for r in denied if r['kind'] == 'series')
        return {'sharedLibraries': sharing, 'labelsExclude': sorted(labels)}

    def _snapshot(self, auth, owner, state):
        users = self.app.request(auth, '/api/v2/users')
        libraries = {row['id']: row['name'] for row in self.app.request(auth, '/api/v1/libraries')}
        rules = state['rules']
        pending = state.get('pending', False)
        series_labels = {rule['label'] for rule in rules.values() if rule['kind'] == 'series'}
        if series_labels and not series_labels.issubset(self.app.request(auth, '/api/v1/sharing-labels')):
            pending = True
        result = []
        for user in users:
            saved = state['accounts'].get(user['id'], {})
            current = self._sharing(user)
            # If another administrator edited Komga directly, respect the new
            # scope. Never restore an older, broader selection over that edit.
            base = saved['base'] if current == saved.get('applied') else current
            grants = saved.get('grants', [])
            if grants != '*':
                grants = sorted(set(grants).intersection(rules))
            if 'ADMIN' not in user['roles']:
                desired = self._project(user, base, grants, state, libraries)
                pending |= (desired['sharedLibraries'] != current or
                            desired['labelsExclude'] != sorted(user['labelsExclude']))
            result.append({**user, 'base': base, 'grants': grants})
        result.sort(key=lambda u: u['email'].casefold())
        data = dict(users=result, libraries=libraries, rules=rules, owner=owner, pending=pending, policies=2, gateway=self.app.gateway)
        data['revision'] = hashlib.sha256(json.dumps(data, sort_keys=True).encode()).hexdigest()
        return data

    def _series_label(self, auth, rule, add):
        path = '/api/v1/series/' + rule['id']
        try:
            metadata = self.app.request(auth, path)['metadata']
        except Failure as error:
            if not add and error.status == 404:
                return
            raise
        labels = set(metadata.get('sharingLabels', []))
        if add:
            labels.add(rule['label'])
        else:
            labels.discard(rule['label'])
        locked = add or rule['wasLocked']
        if labels != set(metadata.get('sharingLabels', [])) or locked != metadata.get('sharingLabelsLock', False):
            self.app.request(auth, path + '/metadata', 'PATCH',
                             {'sharingLabels': sorted(labels), 'sharingLabelsLock': locked})

    def _rule(self, auth, body):
        kind, identifier = body.get('kind'), body.get('id')
        if kind not in ('libraries', 'series', 'books') or not isinstance(identifier, str) or not re.fullmatch(r'[\w-]{1,120}', identifier):
            raise Failure(400, 'Invalid content identifier')
        row = self.app.request(auth, f'/api/v1/{kind}/{identifier}')
        rule = dict(kind=kind, id=identifier, name=row.get('metadata', {}).get('title') or row['name'])
        if kind == 'books':
            rule.update(seriesId=row['seriesId'], libraryId=row['libraryId'])
        if kind == 'series':
            rule.update(libraryId=row['libraryId'], label=self.prefix + uuid.uuid4().hex,
                        wasLocked=row['metadata'].get('sharingLabelsLock', False))
        return rule

    def _apply(self, auth, snapshot, state):
        # Persist an incomplete operation before any multi-account changes.
        # A retry is idempotent and the UI must not claim success until complete.
        state['pending'] = True
        self.app._save_json(self.path, state)
        for user in snapshot['users']:
            if 'ADMIN' in user['roles']:
                continue
            uid = user['id']
            grants = user['grants']
            if grants != '*':
                grants = sorted(set(grants).intersection(state['rules']))
            patch = self._project(user, user['base'], grants, state, snapshot['libraries'])
            state['accounts'][uid] = dict(base=user['base'], applied=patch['sharedLibraries'], grants=grants)
            if patch['sharedLibraries'] != self._sharing(user) or patch['labelsExclude'] != sorted(user['labelsExclude']):
                self.app._save_json(self.path, state)
                self.app.request(auth, '/api/v2/users/' + uid, 'PATCH', patch)
        for rule in state['rules'].values():
            if rule['kind'] == 'series':
                self._series_label(auth, rule, True)
        state.pop('retired', None)
        state['pending'] = False
        self.app._save_json(self.path, state)

    def _save_user(self, auth, snapshot, state, body, user):
        roles = self._ids(body.get('roles'), self.roles | set(user.get('roles', [])))
        shared = body.get('allLibraries')
        if type(shared) is not bool:
            raise Failure(400, 'Specify library access')
        base = dict(all=shared, libraryIds=[] if shared else self._ids(body.get('libraryIds'), snapshot['libraries']))
        grants = body.get('grants')
        if grants != '*':
            grants = self._ids(grants, state['rules'])
        if 'ADMIN' in roles:
            base, grants = dict(all=True, libraryIds=[]), '*'
        patch = self._project(dict(user, roles=roles), base, grants, state, snapshot['libraries'])
        patch['roles'] = roles
        if 'id' in user:
            uid = user['id']
            self.app.request(auth, '/api/v2/users/' + uid, 'PATCH', patch)
        else:
            email, password = body.get('email'), body.get('password')
            if not isinstance(email, str) or not email.strip() or not isinstance(password, str) or not password:
                raise Failure(400, 'Email and password required')
            created = self.app.request(auth, '/api/v2/users', 'POST',
                                       dict(patch, email=email.strip(), password=password))
            uid = created['id']
        # Never persist credentials, email addresses, or complete user DTOs.
        if 'ADMIN' in roles:
            state['accounts'].pop(uid, None)
        else:
            state['accounts'][uid] = dict(base=base, applied=patch['sharedLibraries'], grants=grants)
        self.app._save_json(self.path, state)

    def manage(self, auth, owner, body=None):
        with self.lock:
            state = self._read()
            snapshot = self._snapshot(auth, owner, state)
            if body is None:
                return snapshot
            if body.get('revision') != snapshot['revision']:
                raise Failure(409, 'Reload account permissions')
            action = body.get('action')
            if action in ('protect', 'remove', 'sync'):
                if action == 'protect':
                    rule = self._rule(auth, body)
                    key = rule['kind'] + ':' + rule['id']
                    if 'mode' in body:
                        mode, exceptions = body['mode'], body.get('exceptions', {})
                        ids = {u['id'] for u in snapshot['users']}
                        if (mode not in self.modes or not isinstance(exceptions, dict) or
                                any(uid not in ids or opt not in self.modes for uid, opt in exceptions.items())):
                            raise Failure(400, 'Invalid access rules')
                        if not self.app.gateway:
                            raise Failure(409, 'Set up the client gateway first')
                        stored = state['rules'].setdefault(key, rule)
                        stored.update(mode=mode, exceptions=exceptions)
                    elif rule['kind'] == 'books':
                        raise Failure(400, 'Choose an access mode')
                    else:
                        state['rules'].setdefault(key, rule)
                if action == 'remove':
                    if not isinstance(body.get('key'), str):
                        raise Failure(400, 'Invalid rule')
                    rule = state['rules'].pop(body['key'], None)
                    if not rule:
                        raise Failure(409, 'Missing protection rule')
                    if rule['kind'] == 'series':
                        state.setdefault('retired', []).append(rule['label'])
                        self._series_label(auth, rule, False)
                self._apply(auth, snapshot, state)
            elif action == 'create':
                self._save_user(auth, snapshot, state, body, {'labelsExclude': []})
            else:
                uid = body.get('id')
                user = next((u for u in snapshot['users'] if u['id'] == uid), None)
                if not user or uid == owner:
                    raise Failure(403, 'Cannot change this account')
                if action == 'update':
                    self._save_user(auth, snapshot, state, body, user)
                elif action == 'delete':
                    self.app.request(auth, '/api/v2/users/' + uid, 'DELETE')
                    state['accounts'].pop(uid, None)
                    state.get('personal', {}).pop(uid, None)
                    for rule in state['rules'].values():
                        rule.get('exceptions', {}).pop(uid, None)
                    self.app._save_json(self.path, state)
                else:
                    raise Failure(400, 'Invalid account operation')
            return {'ok': True}


class Application:
    def __init__(self, config):
        self.base = config['komga_url'].rstrip('/')
        parsed = urllib.parse.urlsplit(self.base)
        if parsed.scheme not in ('http', 'https') or not parsed.hostname or parsed.username or parsed.password or parsed.query or parsed.fragment:
            raise ValueError('Use a Komga URL without credentials, query or fragment')
        self.libraries = config.get('libraries', {})
        self.enrollment_roots = [
            (Path(row['komga_root']), Path(row['path']).resolve(strict=True))
            for row in config.get('enrollment_roots', [])
        ]
        if any(not root.is_absolute() or '..' in root.parts
               for root, _ in self.enrollment_roots):
            raise ValueError('Enrollment roots must be absolute Komga paths')
        self.state = Path(config['state_directory'])
        self.state.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.maximum = int(config.get('max_upload_bytes', 2 * 1024**3))
        self.writer = threading.Lock()
        self.enrollments = self.state / 'registered-libraries.json'
        self.enrolled = json.loads(self.enrollments.read_text()) if self.enrollments.exists() else {}
        self.gateway = config.get('client_gateway') is True
        self.sessions = ClientSessions()
        self.access = AccountAccess(self)
        self.enrollment_lock = threading.Lock()
        self.opener = urllib.request.build_opener(NoRedirect(), urllib.request.ProxyHandler({}))

    def request(self, auth, path, method='GET', body=None):
        headers = dict(auth)
        if body is not None:
            body = json.dumps(body).encode()
            headers['Content-Type'] = 'application/json'
        try:
            with self.opener.open(urllib.request.Request(self.base + path, body, headers, method=method), timeout=20) as reply:
                data = reply.read(2 * 1024**2 + 1)
                if len(data) > 2 * 1024**2:
                    raise Failure(502, 'Unexpected Komga response')
                return json.loads(data) if data else None
        except urllib.error.HTTPError as error:
            raise Failure(error.code if error.code in (401, 403, 404) else 502, 'Komga rejected the request') from None
        except (OSError, ValueError):
            raise Failure(502, 'Komga is unavailable') from None

    def identity(self, headers):
        if hasattr(headers, 'get_all') and any(len(headers.get_all(key, [])) > 1 for key in ('Authorization', 'X-API-Key')):
            raise Failure(401, 'Ambiguous Komga credentials')
        auth = {key: headers[key] for key in ('Authorization', 'X-API-Key') if headers.get(key)}
        if len(auth) != 1:
            raise Failure(401, 'Komga authentication required')
        user = self.request(auth, '/api/v2/users/me')
        if not user.get('id'):
            raise Failure(401, 'Invalid Komga identity')
        return auth, user

    def authorize(self, headers):
        auth, user = self.identity(headers)
        if 'ADMIN' not in user.get('roles', []):
            raise Failure(403, 'Komga administrator required')
        # Confirm the effective token's privileges, not only the user's roles.
        self.request(auth, '/api/v1/filesystem', 'POST', {'path': '', 'showFiles': False})
        return auth, user['id']

    def komga_library(self, auth, identifier):
        return self.request(auth, '/api/v1/libraries/' + urllib.parse.quote(identifier, safe=''))

    def _enrollment_path(self, komga_root):
        remote = Path(komga_root)
        if not remote.is_absolute() or '..' in remote.parts:
            raise Failure(403, 'Library root is outside the allowed upload locations')
        for prefix, base in sorted(self.enrollment_roots, key=lambda pair: -len(pair[0].parts)):
            if remote.is_relative_to(prefix):
                relative = remote.relative_to(prefix)
                parts = [component(part) for part in relative.parts]
                return base, parts
        raise Failure(403, 'Library root is outside the allowed upload locations')

    def register_library(self, auth, identifier):
        dto = self.komga_library(auth, identifier)
        if identifier in self.libraries:
            self.library(auth, identifier)
            return {'id': identifier, 'name': dto['name']}
        base, parts = self._enrollment_path(dto['root'])
        self._check_directory(base, parts)
        with self.enrollment_lock:
            enrolled = {**self.enrolled, identifier: dto['root']}
            self._save_json(self.enrollments, enrolled)
            self.enrolled = enrolled
        return {'id': identifier, 'name': dto['name']}

    def _check_directory(self, base, parts, create=False):
        try:
            fd = self._open_directory(base, parts, create=create)
        except (NotADirectoryError, PermissionError) as error:
            raise Failure(403, 'Invalid or inaccessible library folder') from error
        try:
            if not os.access('.', os.W_OK | os.X_OK, dir_fd=fd, effective_ids=True):
                raise Failure(403, 'The companion cannot write to this library')
        finally:
            os.close(fd)

    def ensure_library_folder(self, remote):
        if not isinstance(remote, str) or not remote or str(Path(remote)) != remote:
            raise Failure(400, 'Invalid library folder')
        base, parts = self._enrollment_path(remote)
        if not parts:
            raise Failure(400, 'Choose a folder below an authorized location')
        folder_components('/'.join(parts))
        self._check_directory(base, parts, create=True)
        return {'root': remote}

    def _location(self, identifier, dto):
        # Explicit and previously enrolled IDs stay pinned to their original root.
        mapping = self.libraries.get(identifier)
        expected = self.enrolled.get(identifier)
        if mapping is not None:
            expected = mapping.get('komga_root', mapping['path'])
        root = dto.get('root')
        if not isinstance(root, str) or '..' in Path(root).parts:
            raise Failure(403, 'Invalid library folder')
        if expected is not None and os.path.normpath(root) != os.path.normpath(expected):
            raise Failure(409, 'Configured library root does not match Komga')
        if mapping is not None:
            return Path(mapping['path']).resolve(strict=True), []
        return self._enrollment_path(root)

    def library(self, auth, identifier):
        if identifier not in self.libraries and not self.enrollment_roots:
            raise Failure(403, 'Library is not enabled for uploads')
        dto = self.komga_library(auth, identifier)
        return dto, *self._location(identifier, dto)

    def destinations(self, auth):
        # One live catalog read. Never create directories or persist grants on GET.
        catalog = self.request(auth, '/api/v1/libraries')
        if not isinstance(catalog, list):
            raise Failure(502, 'Unexpected Komga response')
        libraries = []
        for dto in catalog:
            if not isinstance(dto, dict) or not dto.get('id') or not dto.get('name'):
                continue
            try:
                self._check_directory(*self._location(dto['id'], dto))
            except (Failure, OSError, ValueError):
                continue
            libraries.append({k: dto[k] for k in ('id', 'name')})
        libraries.sort(key=lambda library: (library['name'].casefold(), library['id']))
        return {
            'libraries': libraries, 'max_upload_bytes': self.maximum,
            'capabilities': {
                'folders': True, 'batch_scan': True,
                'enrollment': bool(self.enrollment_roots),
                'automatic_libraries': bool(self.enrollment_roots),
                'library_roots': [str(prefix) for prefix, _ in self.enrollment_roots],
            },
        }

    @staticmethod
    def _open_directory(root, parts, create=False, root_fd=None):
        current = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=root_fd)
        try:
            for name in parts:
                if create:
                    try:
                        os.mkdir(name, 0o2770, dir_fd=current)
                    except FileExistsError:
                        pass
                child = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=current)
                os.close(current)
                current = child
            return current
        except Exception:
            os.close(current)
            raise

    def directory(self, auth, record, create=False):
        dto, root, parts = self.library(auth, record['library'])
        current = self._open_directory(root, parts)
        try:
            path = record['folder']
            if path != '':
                child = self._open_directory('.', folder_components(path), create, root_fd=current)
                os.close(current)
                current = child
            return dto, current
        except Exception:
            os.close(current)
            raise

    def folders(self, auth, identifier, parent, after):
        _, fd = self.directory(auth, {'library': identifier, 'folder': parent})
        try:
            # Keep file names, symlinks and hidden directories out of the
            # browser. Only the bounded set of names for this page is returned.
            with os.scandir(fd) as entries:
                names = nsmallest(201, (entry.name for entry in entries
                    if entry.name > after and not entry.name.startswith('.')
                    and entry.is_dir(follow_symlinks=False)))
            return {'folders': names[:200], 'next': names[199] if len(names) > 200 else None}
        finally:
            os.close(fd)

    def create_folder(self, auth, identifier, parent, name):
        name = component(name)
        relative = f'{parent}/{name}' if parent else name
        folder_components(relative)
        _, fd = self.directory(auth, {'library': identifier, 'folder': parent})
        try:
            os.mkdir(name, 0o2770, dir_fd=fd)
            os.fsync(fd)
        finally:
            os.close(fd)
        return {'folder': relative}

    def request_batch_scan(self, auth, owner, identifier, ids):
        if not isinstance(ids, list) or not 1 <= len(ids) <= 100 or any(
            not isinstance(value, str) or str(uuid.UUID(value)) != value for value in ids
        ):
            raise Failure(400, 'Invalid upload IDs')
        if not self.writer.acquire(blocking=False):
            raise Failure(409, 'Upload is still active')
        try:
            self.library(auth, identifier)
            records = {}
            for upload_id in ids:
                record = self.receipt(upload_id, owner)
                if record['status'] != 'uploaded' or record['library'] != identifier:
                    raise Failure(409, 'Uploads are not ready for the requested library')
                records[upload_id] = record
            if not all(record['scan_requested'] for record in records.values()):
                self.request(auth, '/api/v1/libraries/' + urllib.parse.quote(identifier, safe='') + '/scan', 'POST')
                for upload_id, record in records.items():
                    record['scan_requested'] = True
                    self.save(upload_id, record)
            return {'scan_requested': True}
        finally:
            self.writer.release()

    def save(self, identifier, record):
        self._save_json(self.state / (identifier + '.json'), record)

    def _save_json(self, target, record):
        temporary = target.with_suffix('.json.tmp')
        with temporary.open('w', encoding='utf-8') as output:
            json.dump(record, output)
            output.flush()
            os.fsync(output.fileno())
        os.replace(temporary, target)
        fd = os.open(self.state, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)

    def receipt(self, identifier, owner):
        try:
            record = json.loads((self.state / (identifier + '.json')).read_text())
        except FileNotFoundError:
            raise Failure(404, 'Upload not found') from None
        if record['owner'] != owner:
            raise Failure(403, 'Upload belongs to another account')
        return record

    def scan(self, auth, identifier, record):
        try:
            self.request(auth, '/api/v1/libraries/' + urllib.parse.quote(record['library'], safe='') + '/scan', 'POST')
            record['scan_requested'] = True
        except Failure:
            record['scan_requested'] = False
        self.save(identifier, record)
        return record

    def upload(self, identifier, owner, auth, fields, headers, stream):
        if headers.get('Transfer-Encoding') or len(headers.get_all('Content-Length', [])) != 1:
            raise Failure(411, 'A fixed Content-Length is required')
        try:
            size = int(headers['Content-Length'])
        except (ValueError, TypeError):
            raise Failure(400, 'Invalid upload size') from None
        if not 0 < size <= self.maximum:
            raise Failure(413, 'File exceeds the configured upload limit')
        expected = headers.get('X-Content-SHA256', '')
        if not re.fullmatch('[a-f0-9]{64}', expected):
            raise Failure(400, 'SHA256 is required')
        record = dict(owner=owner, library=fields.get('library'), folder='/'.join(folder_components(fields.get('folder'))), filename=component(fields.get('filename')), size=size, sha256=expected, status='receiving', scan_requested=False)
        deferred = fields.get('defer_scan') == '1'
        extension = Path(record['filename']).suffix.lower()
        if extension not in ('.cbz', '.cbr', '.epub', '.pdf'):
            raise Failure(415, 'Use CBZ, CBR, EPUB or PDF')
        if not self.writer.acquire(blocking=False):
            raise Failure(409, 'Another upload is active; check its status before retrying')
        folder_fd = None
        part = '.' + identifier + '.part'
        try:
            try:
                old = self.receipt(identifier, owner)
            except Failure as error:
                if error.status != 404:
                    raise
                old = None
            if old:
                if any(old[k] != record[k] for k in ('owner', 'library', 'folder', 'filename', 'size', 'sha256')):
                    raise Failure(409, 'Upload identity cannot be reused for a different file')
                if old['status'] == 'uploaded':
                    return old
            dto, folder_fd = self.directory(auth, record, create=True)
            flag = 'scanPdf' if extension == '.pdf' else 'scanEpub' if extension == '.epub' else 'scanCbx'
            if not dto.get(flag):
                raise Failure(409, 'Enable this format in the Komga library settings')
            try:
                destination = os.stat(record['filename'], dir_fd=folder_fd, follow_symlinks=False)
            except FileNotFoundError:
                destination = None
            if destination is not None:
                # Recover only our own atomically published inode after a crash.
                try:
                    staged = os.stat(part, dir_fd=folder_fd, follow_symlinks=False)
                except FileNotFoundError:
                    staged = None
                owned_inode = old and (old.get('staged_device'), old.get('staged_inode')) == (destination.st_dev, destination.st_ino)
                owned_link = staged and (staged.st_dev, staged.st_ino) == (destination.st_dev, destination.st_ino)
                if old and old['status'] == 'staged' and (owned_inode or owned_link):
                    old['status'] = 'uploaded'
                    self.save(identifier, old)
                    if staged:
                        os.unlink(part, dir_fd=folder_fd)
                    return old if deferred else self.scan(auth, identifier, old)
                raise Failure(409, 'A file with this name already exists; it was not overwritten')
            try:
                os.unlink(part, dir_fd=folder_fd)
            except FileNotFoundError:
                pass
            self.save(identifier, record)
            fd = os.open(part, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=folder_fd)
            try:
                digest = hashlib.sha256()
                remaining = size
                beginning = b''
                with os.fdopen(fd, 'wb') as output:
                    while remaining:
                        block = stream.read(min(65536, remaining))
                        if not block:
                            raise Failure(400, 'Upload interrupted; no book was published')
                        if not beginning:
                            beginning = block[:1024]
                        digest.update(block)
                        output.write(block)
                        remaining -= len(block)
                    if digest.hexdigest() != expected:
                        raise Failure(422, 'Upload checksum mismatch')
                    magic = b'%PDF-' in beginning if extension == '.pdf' else beginning.startswith(b'Rar!\x1a\x07') if extension == '.cbr' else beginning.startswith(b'PK\x03\x04')
                    if not magic:
                        raise Failure(415, 'File content does not match its extension')
                    output.flush()
                    os.fchmod(output.fileno(), 0o640)
                    os.fsync(output.fileno())
                # Recheck effective authorization and the configured root after
                # a long transfer, before making any book visible to Komga.
                _, current_owner = self.authorize(auth)
                if current_owner != owner:
                    raise Failure(403, 'Komga administrator required')
                # An automatically discovered library can move to another
                # authorized location while the upload is still streaming.
                try:
                    current, current_fd = self.directory(auth, record)
                except (FileNotFoundError, NotADirectoryError):
                    raise Failure(409, 'Upload destination changed during transfer') from None
                try:
                    if current['root'] != dto['root'] or not os.path.sameopenfile(folder_fd, current_fd):
                        raise Failure(409, 'Upload destination changed during transfer')
                finally:
                    os.close(current_fd)
                staged = os.stat(part, dir_fd=folder_fd, follow_symlinks=False)
                record.update(status='staged', staged_device=staged.st_dev, staged_inode=staged.st_ino)
                self.save(identifier, record)
                publish(folder_fd, part, record['filename'])
                os.fsync(folder_fd)
                record['status'] = 'uploaded'
                self.save(identifier, record)
                try:
                    os.unlink(part, dir_fd=folder_fd)
                except FileNotFoundError:
                    pass
            except Exception:
                # Keep a verified staged inode for crash recovery after publication.
                if record['status'] == 'receiving':
                    record['status'] = 'interrupted'
                    self.save(identifier, record)
                    try:
                        os.unlink(part, dir_fd=folder_fd)
                    except FileNotFoundError:
                        pass
                raise
            return record if deferred else self.scan(auth, identifier, record)
        finally:
            if folder_fd is not None:
                os.close(folder_fd)
            self.writer.release()


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass  # Never log credentials, book names or upload queries.

    def reply(self, status, value):
        if isinstance(value, dict) and 'status' in value:
            value = {key: item for key, item in value.items() if key not in ('owner', 'staged_device', 'staged_inode')}
        body = json.dumps(value).encode()
        self.send_response(status)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Cache-Control', 'no-store')
        self.send_header('Connection', 'close')
        self.end_headers()
        self.wfile.write(body)
        self.close_connection = True

    def json_body(self):
        lengths = self.headers.get_all('Content-Length', [])
        if len(lengths) != 1 or self.headers.get('Transfer-Encoding'):
            raise Failure(411, 'A fixed Content-Length is required')
        count = int(lengths[0])
        if not 0 < count <= 16384:
            raise Failure(400, 'Invalid request size')
        value = json.loads(self.rfile.read(count))
        if not isinstance(value, dict):
            raise Failure(400, 'Expected an object')
        return value

    def gateway(self, catalog):
        # Called only by nginx internal locations. Never trust a client-supplied
        # identity, User-Agent, path override, or an upstream administrator key.
        app = self.server.app
        auth, user = app.identity(self.headers)
        uid = user['id']
        state = app.access._read()
        personal, managed, exceptions = app.access._policy(user, state)
        session = self.headers.get('X-KMReader-Session')
        participating = app.sessions.accepts(session, auth, uid, dict(personal, rules=personal.get('rules', {}), managed=managed))
        blocked = {k for k, r in managed.items() if not participating or r['mode'] == 'hide'}
        if not participating:
            blocked.update(set(personal.get('rules', {})) - exceptions)
        if not blocked:
            if catalog:
                raise Failure(403, 'Retry request')
            self.reply(200, {})
            return
        target = self.headers.get('X-Original-URI', '')
        path = target.split('?')[0]
        if (not re.fullmatch(r'/api/[a-zA-Z0-9_./-]+', path) or
                '..' in path or '//' in path or '#' in target):
            raise Failure(403, 'Invalid path')
        method = self.headers.get('X-Original-Method', '')
        if method == 'HEAD':
            method = 'GET'
        policy = CatalogFilter(blocked, {**personal.get('rules', {}), **state['rules']})
        kind = policy.check(app, auth, path, method)
        if not catalog:
            # nginx forwards only checked binary requests directly to Komga.
            # 403 routes catalog requests through the filtering location.
            self.reply(403 if kind else 200, {})
            return
        if not kind or method not in ('GET', 'POST'):
            raise Failure(403, 'Restricted route')
        body = self.json_body() if method == 'POST' else None
        data = app.request(auth, target, method, body)
        self.reply(200, policy.clean(kind, data))

    def dispatch(self):
        try:
            self.connection.settimeout(30)
            url = urllib.parse.urlsplit(self.path)
            app = self.server.app
            if url.path == '/v1/me/locks' and self.command in ('GET', 'POST'):
                auth, user = app.identity(self.headers)
                body = self.json_body() if self.command == 'POST' else None
                self.reply(200, app.access.personal(user, auth, body))
                return
            if app.gateway and url.path in ('/internal/check', '/internal/catalog'):
                self.gateway(url.path == '/internal/catalog')
                return
            auth, owner = app.authorize(self.headers)
            if url.path == '/v1/update' and self.command in ('GET', 'POST'):
                updater = getattr(self.server, 'updater', None)
                if self.command == 'GET':
                    result = updater.status(check=url.query == 'check=1') if updater else {'managed': False}
                    self.reply(200, result)
                    return
                if updater is None:
                    raise Failure(409, 'One-time setup required')
                if self.headers.get_content_type() != 'application/json':
                    raise Failure(415, 'Expected JSON')
                body = self.json_body()
                if set(body) != {'revision'} or type(body['revision']) is not int:
                    raise Failure(400, 'Expected release revision only')
                try:
                    updater.stage(self.server, body['revision'])
                except ValueError:
                    raise Failure(400, 'Invalid signed release') from None
                except RuntimeError:
                    raise Failure(409, 'Service busy or release no longer available') from None
                except Exception:
                    logging.error('Companion update failed')
                    raise Failure(503, 'Could not stage release') from None
                try:
                    self.reply(202, {'restarting': True})
                finally:
                    self.server.shutdown()
                return
            if url.path == '/v1/access' and self.command in ('GET', 'POST'):
                body = self.json_body() if self.command == 'POST' else None
                self.reply(200, self.server.app.access.manage(auth, owner, body))
                return
            if self.command == 'GET' and url.path == '/v1/libraries':
                self.reply(200, self.server.app.destinations(auth))
                return
            if self.command == 'POST' and url.path == '/v1/library-folders':
                self.reply(200, self.server.app.ensure_library_folder(self.json_body().get('root')))
                return
            library_route = re.fullmatch('/v1/libraries/([^/]+)/(folders|enroll|scan)', url.path)
            if library_route:
                library = urllib.parse.unquote(library_route[1])
                if not library or len(library) > 120 or any(c in library for c in '/\\'):
                    raise Failure(400, 'Invalid library')
                if library_route[2] == 'folders' and self.command == 'GET':
                    query = urllib.parse.parse_qs(url.query, strict_parsing=True)
                    parent = query.get('parent', [''])[0]
                    after = query.get('after', [''])[0]
                    self.reply(200, self.server.app.folders(auth, library, parent, after))
                elif library_route[2] == 'folders' and self.command == 'POST':
                    body = self.json_body()
                    self.reply(201, self.server.app.create_folder(auth, library, body.get('parent'), body.get('name')))
                elif library_route[2] == 'enroll' and self.command == 'POST':
                    self.reply(200, self.server.app.register_library(auth, library))
                elif library_route[2] == 'scan' and self.command == 'POST':
                    self.reply(200, self.server.app.request_batch_scan(auth, owner, library, self.json_body().get('uploads')))
                else:
                    raise Failure(405, 'Method not allowed')
                return
            match = re.fullmatch('/v1/uploads/([a-f0-9-]{36})(/scan)?', url.path)
            if not match:
                raise Failure(404, 'Unknown endpoint')
            identifier = str(uuid.UUID(match[1]))
            if identifier != match[1]:
                raise Failure(400, 'Invalid upload ID')
            if self.command == 'GET' and not match[2]:
                self.reply(200, self.server.app.receipt(identifier, owner))
            elif self.command == 'POST' and match[2]:
                if not self.server.app.writer.acquire(blocking=False):
                    raise Failure(409, 'Upload is still active')
                try:
                    record = self.server.app.receipt(identifier, owner)
                    if record['status'] != 'uploaded':
                        raise Failure(409, 'Check or retry the interrupted upload first')
                    self.reply(200, self.server.app.scan(auth, identifier, record))
                finally:
                    self.server.app.writer.release()
            elif self.command == 'PUT' and not match[2]:
                fields = urllib.parse.parse_qs(url.query, strict_parsing=True)
                required = {'library', 'folder', 'filename'}
                if not required <= set(fields) <= required | {'defer_scan'} or any(len(v) != 1 for v in fields.values()) or fields.get('defer_scan', ['1']) != ['1']:
                    raise Failure(400, 'Invalid upload destination')
                record = self.server.app.upload(identifier, owner, auth, {k: v[0] for k, v in fields.items()}, self.headers, self.rfile)
                self.reply(200, record)
            else:
                raise Failure(405, 'Method not allowed')
        except Failure as error:
            self.reply(error.status, {'error': error.message})
        except (ValueError, FileNotFoundError):
            self.reply(400, {'error': 'Invalid destination or request'})
        except FileExistsError:
            self.reply(409, {'error': 'Destination already exists; no file was overwritten'})
        except (OSError, socket.timeout) as error:
            logging.warning('Storage/connection failure: errno=%s', getattr(error, 'errno', None))
            try:
                self.reply(503, {'error': 'Storage or connection unavailable; check upload status before retrying'})
            except OSError:
                pass

    do_GET = do_PUT = do_POST = dispatch


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True
    workers = 8

    def __init__(self, address, app):
        super().__init__(address, Handler)
        self.app = app
        self.slots = threading.BoundedSemaphore(self.workers)

    def handle_error(self, request, address):
        logging.error('Request handler interrupted')

    def process_request(self, request, address):
        if not self.slots.acquire(blocking=False):
            request.close()
            return
        try:
            super().process_request(request, address)
        except Exception:
            self.slots.release()
            raise

    def process_request_thread(self, request, address):
        try:
            super().process_request_thread(request, address)
        finally:
            self.slots.release()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--config', required=True, type=Path)
    parser.add_argument('--port', type=int, default=8788)
    args = parser.parse_args()
    app = Application(json.loads(args.config.read_text()))
    with Server(('127.0.0.1', args.port), app) as server:
        server.serve_forever()


if __name__ == '__main__':
    main()

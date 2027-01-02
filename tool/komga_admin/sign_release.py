"""Maintainer tool. The Ed25519 signing key stays outside the repository."""
import argparse
import base64
import hashlib
import json
from pathlib import Path
import subprocess
import tempfile

if __package__:
    from .launcher import ROOT, message, verify
else:
    from launcher import ROOT, message, verify


def sign(root, key, revision):
    source = (root / 'server.py').read_bytes()
    digest = hashlib.sha256(source).hexdigest()
    output = root / 'release.json'
    if output.exists() and revision <= json.loads(output.read_text())['revision']:
        raise ValueError('Increase the service revision')
    with tempfile.TemporaryDirectory() as tmp:
        data = Path(tmp) / 'data'
        data.write_bytes(message(revision, digest))
        signature = subprocess.check_output([
            'openssl', 'pkeyutl', '-sign', '-rawin', '-inkey', key, '-in', data,
        ])
    manifest = dict(revision=revision, sha256=digest, signature=base64.b64encode(signature).decode())
    verify(dict(manifest, source=base64.b64encode(source).decode()), root)
    output.write_text(json.dumps(manifest, indent=2) + '\n')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--key', required=True, type=Path)
    parser.add_argument('--revision', required=True, type=int)
    args = parser.parse_args()
    sign(ROOT, args.key, args.revision)

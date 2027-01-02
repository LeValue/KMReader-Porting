"""Package an already signed revision. Does not require the private key."""
import argparse
import json
from pathlib import Path
import zipfile

from .launcher import ROOT, bundled, verify


def package(directory):
    payload = bundled()
    verify(payload)
    revision = payload['revision']
    directory.mkdir(parents=True, exist_ok=True)
    name = f'kmreader-admin-r{revision}'
    (directory / f'{name}.json').write_text(json.dumps(payload, separators=(',', ':')) + '\n')
    with zipfile.ZipFile(directory / f'{name}.zip', 'w', zipfile.ZIP_DEFLATED) as archive:
        for path in ('server.py', 'launcher.py', 'release.json', 'update-public.pem',
                     'install-updates.sh', 'config.example.json'):
            archive.write(ROOT / path, path)
        for path in sorted((ROOT / 'debian').glob('*')):
            if path.is_file():
                archive.write(path, 'debian/' + path.name)
        archive.write(ROOT.parents[1] / 'docs/KOMGA_LIBRARY_MANAGEMENT.md', 'README.md')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('directory', type=Path)
    package(parser.parse_args().directory)

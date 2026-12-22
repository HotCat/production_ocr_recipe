#!/usr/bin/env python3
"""Opt in to the new app in an existing launcher JSON, preserving site settings."""
import argparse
import copy
from datetime import datetime
import json
from pathlib import Path
import shutil
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from launcher.config import ConfigStore, REPOSITORY


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--config', type=Path, help='Launcher JSON; default is the current user configuration')
    args = parser.parse_args()
    store = ConfigStore(args.config)
    existed = store.path.exists()
    config = store.load()
    identity = 'PackagingBack+Compare'
    if any(p['id'] == identity for p in config['programs']):
        print(f'{identity} already available: {store.path}')
        return
    defaults = json.loads((REPOSITORY / 'launcher/defaults.json').read_text(encoding='utf-8'))
    program = copy.deepcopy(next(p for p in defaults['programs'] if p['id'] == identity))
    # Camera candidates are site-managed. Add the clone's default without
    # changing any existing candidate, parameter value or environment mapping.
    camera = program['values']['camera']
    if camera not in config['cameras']:
        config['cameras'].append(camera)
    config['programs'].append(program)
    if existed:
        backup = store.path.with_name(store.path.name + '.before-packaging-back-' + datetime.now().strftime('%Y%m%d-%H%M%S-%f'))
        shutil.copy2(store.path, backup)
        print(f'Backup: {backup}')
    store.update(config)
    print(f'Added 包装盒背面文字比对: {store.path}')
    print('Reload the launcher configuration; set this station’s camera and Modbus endpoint before production.')


if __name__ == '__main__':
    main()

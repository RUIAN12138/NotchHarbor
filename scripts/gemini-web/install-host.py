#!/usr/bin/python3
"""Register the local receiver for the Notch Harbor Chrome extension."""
import base64
import hashlib
import json
from pathlib import Path

root = Path(__file__).resolve().parent
manifest = json.loads((root / 'extension/manifest.json').read_text())
digest = hashlib.sha256(base64.b64decode(manifest['key'])).hexdigest()
extension_id = ''.join(chr(ord('a') + int(n, 16)) for n in digest[:32])
host = dict(name='com.notchharbor.gemini_usage', description='Notch Harbor Gemini quota receiver',
            path=str(root / 'host.py'), type='stdio',
            allowed_origins=['chrome-extension://' + extension_id + '/'])
directory = Path.home() / 'Library/Application Support/Google/Chrome/NativeMessagingHosts'
directory.mkdir(mode=0o700, parents=True, exist_ok=True)
(directory / (host['name'] + '.json')).write_text(json.dumps(host, indent=2))
print('Chrome host registered for', extension_id)

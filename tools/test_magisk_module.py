"""Run with python3 tools/test_magisk_module.py (PowerShell parity needs pwsh)."""
import hashlib
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

TOOLS = Path(__file__).resolve().parent
APK = 'system/priv-app/F-DroidPrivilegedExtension/F-DroidPrivilegedExtension.apk'
XML = 'system/etc/permissions/privapp-permissions-org.fdroid.fdroid.privileged.xml'


class ModulePackaging(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name) / 'tools'
        self.template = self.root / 'magisk-module-template'
        shutil.copytree(TOOLS / self.template.name, self.template)
        self.apk = self.root / 'extension.apk'
        self.apk.write_bytes(b'PK\x03\x04\r\n\x00\xff')
        # A used template must never silently arm a new installation.
        (self.template / 'mode').write_text('persistent\n')
        (self.template / 'post-fs-data.sh').write_text('exit 1\n')
        xml = self.template / XML
        xml.write_bytes(xml.read_bytes().replace(b'\r\n', b'\n').replace(b'\n', b'\r\n'))

    def pack(self, suffix, *command):
        script = self.root / ('make_magisk_module.' + suffix)
        shutil.copyfile(TOOLS / script.name, script)
        output = self.root / (suffix + '.zip')
        subprocess.run([*command, script, self.apk, output], check=True)
        with zipfile.ZipFile(output) as archive:
            self.assertNotIn('mode', archive.namelist())
            self.assertNotIn('post-fs-data.sh', archive.namelist())
            self.assertEqual(archive.read(APK), self.apk.read_bytes())
            self.assertNotIn(b'\r', archive.read(XML))
            self.assertEqual(archive.getinfo('post-mount.sh').external_attr >> 16 & 0o777, 0o755)
            expected = ''.join(f'{hashlib.sha256(archive.read(n)).hexdigest()}  {n}\n' for n in (XML, APK))
            self.assertEqual(archive.read('payload.sha256'), expected.encode())
            return {n: archive.read(n) for n in archive.namelist()}

    def test_python(self):
        self.pack('py', sys.executable)

    @unittest.skipUnless(shutil.which('pwsh'), 'requires PowerShell')
    def test_powershell_parity(self):
        self.assertEqual(self.pack('ps1', 'pwsh', '-NoProfile', '-File'), self.pack('py', sys.executable))


if __name__ == '__main__':
    unittest.main()

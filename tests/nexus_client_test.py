"""Phase 3A Nexus Mods client: nxm:// parsing, domain mapping, version compare, API key store.

Compiles macos/FNVNexusClient.m together with tests/nexus_client_test.m and runs the synthetic
suite. 100% offline: no HTTP request is made, the API key store is redirected to a scratch file
with MACBETH_NEXUS_CONFIG and its 0600 permissions are verified with POSIX stat(). Application
Support, where downloadsDirectoryForGameDir: creates MacBeth/Downloads/<Game>, is redirected to a
scratch home with CFFIXED_USER_HOME so the developer's real folders are never touched.
"""
import os
import subprocess
import tempfile
from pathlib import Path

root = Path(__file__).resolve().parents[1]
macos = root / 'macos'

with tempfile.TemporaryDirectory(prefix='fnv-nexus-client-') as temp:
    work = Path(temp)
    binary = work / 'nexus-client-test'
    subprocess.run(
        [
            'xcrun', 'clang',
            '-fobjc-arc',
            '-O1',
            '-Wall',
            '-Wextra',
            '-Werror',
            '-I', str(macos),
            '-framework', 'AppKit',
            '-framework', 'Foundation',
            str(macos / 'FNVNexusClient.m'),
            str(root / 'tests/nexus_client_test.m'),
            '-o', str(binary),
        ],
        check=True,
    )
    # Foundation resolves Application Support from CFFIXED_USER_HOME (not HOME).
    home = work / 'home'
    home.mkdir()
    env = dict(os.environ, CFFIXED_USER_HOME=str(home))
    result = subprocess.run([str(binary)], text=True, capture_output=True, env=env)
    print(result.stdout.strip())
    if result.returncode:
        if result.stderr.strip():
            print(result.stderr.strip(), flush=True)
        raise SystemExit(f'nexus client tests failed (exit {result.returncode})')

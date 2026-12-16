"""Unit tests for the generic MPI package installer (macos/FNVMpiInstaller.m)."""
import subprocess
import tempfile
import zipfile
from pathlib import Path

from native_test_toolchain import COMPILER

root = Path(__file__).resolve().parents[1]
macos = root / 'macos'


def main():
    with tempfile.TemporaryDirectory() as td:
        work = Path(td)
        plain_zip = work / 'PlainMod.zip'
        with zipfile.ZipFile(plain_zip, 'w') as zf:
            zf.writestr('Data/PlainMod.esp', b'TES4')
            zf.writestr('Readme.txt', b'hello')

        mpi_zip = work / 'TtwFake.zip'
        with zipfile.ZipFile(mpi_zip, 'w') as zf:
            zf.writestr('Tale of Two Wastelands 3.4.mpi', b'FAKE_MPI_DATA')
            zf.writestr('TTW Install.exe', b'MZ_FAKE_WINDOWS_EXE')

        binary = work / 'mpi_installer_test'
        cmd = [
            *COMPILER, '-fobjc-arc', '-O2', '-Wall', '-Wextra', '-Wno-unused-parameter',
            f'-I{macos}',
            str(macos / 'FNVMpiInstaller.m'),
            str(root / 'tests/mpi_installer_test.m'),
            '-framework', 'Foundation',
            '-framework', 'AppKit',
            '-framework', 'UniformTypeIdentifiers',
            '-o', str(binary),
        ]
        subprocess.check_call(cmd)
        subprocess.check_call([str(binary), str(plain_zip), str(mpi_zip)])


if __name__ == '__main__':
    main()

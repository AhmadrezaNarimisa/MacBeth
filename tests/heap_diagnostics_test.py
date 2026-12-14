from native_test_toolchain import COMPILER, PLATFORM_FLAGS, LIBRARIES
import signal,subprocess,tempfile
from pathlib import Path
root=Path(__file__).resolve().parents[1];host=root/'upstream/recomp/host'
with tempfile.TemporaryDirectory() as temp:
    temp=Path(temp)
    def build(name,extra=()):
        binary=temp/name
        subprocess.run([*COMPILER,*PLATFORM_FLAGS,'-O1',*extra,'-I',str(root/'macos'),'-I',str(host),'-I',str(root/'upstream/recomp'),str(root/'tests/heap_diagnostics_test.c'),*LIBRARIES,'-o',str(binary)],check=True)
        return binary
    # The corruption detector is a debug build: the ownership ledger and guard bytes only exist
    # with -DFNV_HEAP_DEBUG.
    binary=build('heap-diagnostic-test',('-DFNV_HEAP_DEBUG',))
    for mode,reason in [('tail','tail-overwrite'),('header','size-header-overwrite'),('class','class-header-overwrite'),('double-free','freed-pointer'),('unowned','unowned-pointer'),('bad-free-list','free-list-pointer'),('live-free-list','free-list-pointer')]:
        run=subprocess.run([str(binary),mode],capture_output=True,text=True,timeout=10)
        assert run.returncode == -signal.SIGABRT and '[heap-corruption]' in run.stderr and 'reason='+reason in run.stderr,(mode,run.returncode,run.stderr)
        print('PASS: first fault stopped:',mode,reason)
    subprocess.run([str(binary),'valid'],check=True,timeout=20)
    print('PASS: debug build (ledger + guard bytes) validated allocation/reallocation/reuse')
    # The production allocator (no -DFNV_HEAP_DEBUG) must behave identically for correct programs:
    # same addresses, same capacities, same reuse, and gmalloc_uninit must hand out working memory.
    fast=build('heap-diagnostic-fast-test')
    subprocess.run([str(fast),'valid'],check=True,timeout=20)
    print('PASS: production build (no ledger) validated allocation/reallocation/reuse')
    subprocess.run([str(fast),'uninit'],check=True,timeout=20)
    print('PASS: production build gmalloc_uninit')

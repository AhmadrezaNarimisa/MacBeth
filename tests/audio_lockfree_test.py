"""Stress-test lock-free DirectSound (FNVAudioMixer.c) and XAudio2 (FNVXAudioMixer.c) mixers."""
from pathlib import Path
import subprocess
import tempfile

from native_test_toolchain import COMPILER, PLATFORM_FLAGS, LIBRARIES

ROOT = Path(__file__).resolve().parents[1]

with tempfile.TemporaryDirectory(prefix="fnv-audio-lockfree-") as temp:
    binary = Path(temp) / "audio-lockfree-test"
    subprocess.run(
        [
            *COMPILER,
            *PLATFORM_FLAGS,
            "-O2",
            "-Wall",
            "-Wextra",
            "-DFNV_GAME_SKYRIM",
            "-I",
            str(ROOT / "macos"),
            str(ROOT / "tests/audio_lockfree_test.c"),
            str(ROOT / "macos/FNVAudioMixer.c"),
            str(ROOT / "macos/FNVXAudioMixer.c"),
            *LIBRARIES,
            "-o",
            str(binary),
        ],
        check=True,
    )
    res = subprocess.run([str(binary)], capture_output=True, text=True, timeout=30)
    print(res.stdout + res.stderr, flush=True)
    assert res.returncode == 0, f"audio_lockfree_test failed (exit {res.returncode})"
    assert "all lock-free audio checks passed" in res.stdout

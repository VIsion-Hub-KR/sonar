"""Build the vendored BSD SpeexDSP AEC and a tiny native bridge; no runtime dependency."""
from pathlib import Path
import subprocess

def build_echo(root, staging):
    root, staging = Path(root), Path(staging)
    source = root/'200 Work/Vendor/speexdsp/speexdsp-1.2.1'
    library = source/'libspeexdsp/.libs/libspeexdsp.a'
    if not library.exists():
        subprocess.run(['./configure','--disable-shared','--enable-static','--disable-examples',
                        'CFLAGS=-O2 -arch arm64 -mmacosx-version-min=15.0'],cwd=source,check=True,stdout=subprocess.DEVNULL)
        subprocess.run(['make','-j2'],cwd=source,check=True,stdout=subprocess.DEVNULL)
    bridge = staging/'NativeEcho.o'
    subprocess.run(['clang','-O2','-arch','arm64','-mmacosx-version-min=15.0','-I'+str(source/'include'),
                    '-c',str(root/'NativeEcho.c'),'-o',str(bridge)],check=True)
    return ['-import-objc-header',str(root/'NativeEcho.h'),str(bridge),str(library)]

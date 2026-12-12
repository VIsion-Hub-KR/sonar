#!/usr/bin/env python3
"""Install the verified local app without restarting an active recording."""
from pathlib import Path
import argparse
import plistlib
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent
SOURCE = ROOT / '300 Outputs/Sonar.app'
INSTALLED = Path('/Applications/Sonar.app')
IDENTIFIER = 'com.visionhub.locallecture'
REGISTER = Path('/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister')


def verify(app):
    app = Path(app).absolute()
    info = plistlib.loads((app/'Contents/Info.plist').read_bytes())
    if info.get('CFBundleIdentifier') != IDENTIFIER:
        raise ValueError('다른 앱을 덮어쓸 수 없습니다: '+str(app))
    subprocess.run(['codesign', '--verify', '--strict', str(app)], check=True)
    return info


def install(source=SOURCE, destination=INSTALLED):
    source, destination = Path(source).absolute(), Path(destination).absolute()
    verify(source)
    if destination.is_symlink():
        raise ValueError('앱 설치 위치가 심볼릭 링크입니다: '+str(destination))
    if destination.exists():
        verify(destination)
    # Validate a local copy before touching the installed bundle. Keep an
    # existing directory stable so a mapped executable/active session survives.
    with tempfile.TemporaryDirectory(prefix='.lecture-install-', dir=destination.parent) as temporary:
        staged = Path(temporary)/destination.name
        shutil.copytree(source, staged)
        verify(staged)
        if not destination.exists():
            staged.replace(destination)
        else:
            files = sorted(path for path in staged.rglob('*') if path.is_file())
            files.sort(key=lambda path: path.relative_to(staged).parts[1] == '_CodeSignature')
            for path in files:
                target = destination/path.relative_to(staged)
                target.parent.mkdir(parents=True, exist_ok=True)
                installing = target.with_name(target.name+'.installing')
                shutil.copy2(path, installing)
                installing.replace(target)
            # Remove only generated speech-runtime files absent from the new
            # signed bundle. Unlinking preserves existing mapped native code.
            speech = destination/'Contents/Resources/LocalSpeech'
            expected = {path.relative_to(staged/'Contents/Resources/LocalSpeech') for path in (staged/'Contents/Resources/LocalSpeech').rglob('*') if path.is_file()}
            if expected:
                for path in speech.rglob('*'):
                    if path.is_file() and path.relative_to(speech) not in expected:
                        path.unlink()
    for attr in ['com.apple.FinderInfo', 'com.apple.ResourceFork']:
        subprocess.run(['xattr', '-dr', attr, str(destination)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    info = verify(destination)
    # Notify IconServices after a verified nested-file update. Such updates
    # leave the app directory modification date unchanged; refresh this bundle
    # before registering it so a generic icon does not stay cached.
    destination.touch()
    subprocess.run([str(REGISTER), '-f', str(destination)], check=True, stdout=subprocess.DEVNULL)
    if destination == INSTALLED:
        from record_links import install as install_record_links
        install_record_links(destination)
    print(f'Installed build {info["CFBundleVersion"]}: {destination}')
    return destination


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', type=Path, default=SOURCE)
    parser.add_argument('--destination', type=Path, default=INSTALLED)
    args = parser.parse_args()
    install(args.source, args.destination)

#!/usr/bin/env python3
"""Rebuild the offline WYSIWYG bundle in a disposable local directory."""
import json
from pathlib import Path
import shutil
import subprocess
import tempfile

root = Path(__file__).resolve().parent
with tempfile.TemporaryDirectory(prefix='lecture-editor-build-') as temporary:
    build = Path(temporary)
    for name in ['package.json', 'package-lock.json', 'editor.js', 'editor.css', 'note-blocks.js']:
        shutil.copy2(root/name, build/name)
    subprocess.run(['npm', 'ci', '--ignore-scripts', '--no-audit', '--no-fund'], cwd=build, check=True)
    out = root/'dist'
    out.mkdir(exist_ok=True)
    subprocess.run([str(build/'node_modules/.bin/esbuild'), str(build/'editor.js'), '--bundle', '--minify', '--format=iife', '--target=safari17', '--legal-comments=eof', '--outfile='+str(out/'editor.js')], cwd=build, check=True)
    html = (root/'editor.html').read_text().replace('/*EDITOR_CSS*/', (out/'editor.css').read_text()).replace('/*EDITOR_JS*/', (out/'editor.js').read_text().replace('</script', '<\\/script'))
    (out/'editor.html').write_text(html)
    licenses = []
    for package in (build/'node_modules').rglob('package.json'):
        try: meta = json.loads(package.read_text())
        except (ValueError, OSError): continue
        for file in package.parent.iterdir():
            if file.is_file() and file.name.lower() in ['license', 'license.md', 'license.txt', 'copying']:
                licenses.append(f"\n--- {meta.get('name')} {meta.get('version')} ---\n"+file.read_text(errors='replace'))
                break
    (out/'editor-LICENSES.txt').write_text('\n'.join(licenses))
    (out/'editor-provenance.json').write_text(json.dumps({'editor':'Milkdown CrepeBuilder','version':'7.23.0','source':'https://github.com/Milkdown/milkdown','license':'MIT','dependencies':'package-lock.json','bundler':'esbuild 0.28.2','features':['WYSIWYG','block-menu','selection-toolbar','top-bar','tables','lists'],'runtime_network':False}, indent=2)+'\n')
print(out/'editor.html')

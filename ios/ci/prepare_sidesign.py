#!/usr/bin/env python3
"""Prepare the A1 source dependencies in a disposable, ignored build directory.
No account credentials or signing materials are used. Only pinned public refs.
"""
import json
from pathlib import Path
import re
import subprocess
import tempfile
import shutil

PINS = {
    'SideSign': ('SideStore/SideSign', '752d1ef602aa792a432ffa1e71646dc1ecf7363c'),
    'AnisetteKit': ('mahee96/AnisetteKit', 'db8b41022697b6c19be8a5f01a1ce834145a2a26'),
    'CodeSignKit': ('mahee96/CodeSignKit', 'd0c67710fda9a2646b9e829cb2cf443892728371'),
    'GSACryptoKit': ('mahee96/GSACryptoKit', 'eae2590eaf17fe98ce9c76b3ec2bd42b780eb123'),
    'libdeflate': ('SideStore/libdeflate', 'da6c7dae03b78dc71af973664575e4209786fbfe'),
}


def patch_manifest(source):
    # SideSign pins transitives in its Package.resolved, but its manifest uses
    # floating branches. Resolve the same source through local pinned packages.
    for name, (repo, _) in PINS.items():
        if name == 'SideSign':
            continue
        pattern = r'(?m)^(\s*)\.package\(url: "https://github\.com/'+re.escape(repo)+r'(?:\.git)?",\s*branch: "(?:main|master)"\),'
        source, count = re.subn(pattern, lambda m: m.group(1)+f'.package(path: "../{name}"),', source)
        if count != 1:
            raise ValueError('Upstream manifest changed: '+name)
    return source


def suppress_logging(source):
    # Both upstream libraries print some raw Apple failures in debugLog even
    # with verbose logging disabled. Drop these messages at the sink.
    for fn in ('debugLog','verboseLog'):
        anchor = f'public func {fn}(_ text: @autoclosure () -> String) {{'
        if source.count(anchor) != 1:
            raise ValueError('Upstream logger changed: '+fn)
        # Keep old body under a compile-time disabled condition so the complete
        # source and the local changes can be reviewed and redistributed.
        start = source.index(anchor)+len(anchor)
        end = source.index('\n}',start)
        source = source[:start]+'\n    // IPA Signer privacy patch: never evaluate authentication log payloads.\n    #if IPA_SIGNER_UNSAFE_UPSTREAM_LOGGING'+source[start:end]+'\n    #endif'+source[end:]
    return source


def prepare(output):
    output = Path(output).resolve()
    if output.exists():
        raise ValueError('Existing dependency directory preserved; use a fresh build directory or explicitly remove the old generated dependency tree.')
    output.parent.mkdir(parents=True,exist_ok=True)
    root = Path(tempfile.mkdtemp(prefix='ipa-sidesign-',dir=output.parent))
    try:
        for name,(repo,sha) in PINS.items():
            path=root/name
            path.mkdir()
            subprocess.run(['git','init','-q',str(path)],check=True)
            subprocess.run(['git','-C',str(path),'fetch','--depth=1',f'https://github.com/{repo}.git',sha],check=True)
            subprocess.run(['git','-C',str(path),'checkout','--detach','FETCH_HEAD'],check=True)
            actual=subprocess.check_output(['git','-C',str(path),'rev-parse','HEAD'],text=True).strip()
            if actual != sha:
                raise ValueError('Dependency revision mismatch: '+name)
        manifest=root/'SideSign/Package.swift';manifest.write_text(patch_manifest(manifest.read_text()),encoding='utf8')
        for file in ('SideSign/Sources/Logging.swift','AnisetteKit/Sources/AnisetteKitLogging.swift'):
            p=root/file;p.write_text(suppress_logging(p.read_text()),encoding='utf8')
        (root/'source-pins.json').write_text(json.dumps(PINS,indent=2)+'\n',encoding='utf8')
        root.rename(output)
    finally:
        if root.exists(): shutil.rmtree(root)
    print('SIDESIGN_SOURCE_PREPARED=YES (not an iOS build or runtime result)')

if __name__=='__main__':
    prepare(Path(__file__).resolve().parents[2]/'.build/ipa-sidesign')

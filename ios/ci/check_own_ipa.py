"""Check the actual IPA structure and release version; not a signature verifier."""
import argparse
import plistlib
import re
import stat
import unicodedata
import zipfile
from pathlib import Path, PurePosixPath

MAIN = 'com.deerma.ipasigner.mobile'
SHARE = MAIN + '.shareimport'
PROJECT = Path(__file__).resolve().parents[1] / 'IPASignerMobile/project.yml'


def expected_release(project=PROJECT):
    text = Path(project).read_text(encoding='utf-8')
    def value(key, pattern):
        matches = re.findall(r'^\s*' + key + r':\s*"(' + pattern + r')"\s*$', text, re.M)
        if len(matches) != 1:
            raise ValueError('RELEASE_VERSION_CONFIGURATION')
        return matches[0]
    return value('MARKETING_VERSION', r'[0-9]+\.[0-9]+\.[0-9]+'), value('CURRENT_PROJECT_VERSION', r'[0-9]+')


def check(path, *, project=PROJECT):
    version, build = expected_release(project)
    with zipfile.ZipFile(path) as z:
        names = z.namelist()
        if len(names) != len(set(names)):
            raise ValueError('DUPLICATE_ZIP_MEMBER')
        # ZIP paths must have one canonical spelling on case-insensitive Apple filesystems.
        paths = {}
        for item in z.infolist():
            n = item.filename
            raw = n[:-1] if item.is_dir() else n
            parts = raw.split('/')
            if (item.orig_filename != n or '\\' in n or any(p in ('', '.', '..') for p in parts)
                    or any(ord(c) < 32 or ord(c) == 127 for c in raw)):
                raise ValueError('UNSAFE_ZIP_MEMBER')
            key = unicodedata.normalize('NFC', raw).casefold()
            if key in paths:
                raise ValueError('AMBIGUOUS_ZIP_MEMBER')
            paths[key] = (raw, item)
        parents = {}
        for raw, item in paths.values():
            parts = raw.split('/')
            for i in range(1, len(parts)):
                parent = '/'.join(parts[:i])
                key = unicodedata.normalize('NFC', parent).casefold()
                if parents.setdefault(key, parent) != parent:
                    raise ValueError('AMBIGUOUS_ZIP_PARENT')
                entry = paths.get(key)
                if entry is not None and (entry[0] != parent or not entry[1].is_dir()
                                          or stat.S_IFMT(entry[1].external_attr >> 16) not in (0, stat.S_IFDIR)):
                    raise ValueError('AMBIGUOUS_ZIP_PARENT')
        mains = [n for n in names if len(PurePosixPath(n).parts) == 3 and n.startswith('Payload/') and n.endswith('.app/Info.plist')]
        if len(mains) != 1:
            raise ValueError('MAIN_COUNT')
        main_root = mains[0].rsplit('/', 1)[0]
        extensions = [n for n in names if n.endswith('.appex/Info.plist')]
        if extensions != [main_root + '/PlugIns/ShareImport.appex/Info.plist']:
            raise ValueError('EXTENSION_COUNT_OR_LAYOUT')
        extension_root = main_root + '/PlugIns/ShareImport.appex'
        for raw, item in paths.values():
            if raw == 'Payload' and item.is_dir():
                continue
            if raw != main_root and not raw.startswith(main_root + '/'):
                raise ValueError('UNEXPECTED_PAYLOAD_MEMBER')
            # This is our own fixed two-component app, not a general IPA validator.
            parts = raw.split('/')
            for i, part in enumerate(parts[2:], start=2):
                if part.lower().endswith(('.app', '.appex')) and '/'.join(parts[:i + 1]) != extension_root:
                    raise ValueError('UNEXPECTED_COMPONENT')
        # Archive links are retained, but may only resolve to entries in this app.
        # Resolve each path component (including framework directory aliases), not
        # just the final spelling. Reject dangling links and cycles before publication.
        entries = {raw: item for raw, item in paths.values()}
        directories = set(parents.values()) | {raw for raw, item in entries.items() if item.is_dir()}
        links = {}
        for raw, item in entries.items():
            kind = stat.S_IFMT(item.external_attr >> 16)
            if kind not in (0, stat.S_IFREG, stat.S_IFDIR, stat.S_IFLNK) or (item.is_dir() and kind not in (0, stat.S_IFDIR)) or (not item.is_dir() and kind == stat.S_IFDIR):
                raise ValueError('UNSUPPORTED_ZIP_FILE_TYPE')
            if kind == stat.S_IFLNK:
                if not 0 < item.file_size <= 4096:
                    raise ValueError('UNSAFE_ZIP_LINK')
                try:
                    target = z.read(item).decode('utf-8')
                except UnicodeDecodeError as e:
                    raise ValueError('UNSAFE_ZIP_LINK') from e
                if target.startswith('/') or '\\' in target or any(ord(c) < 32 or ord(c) == 127 for c in target):
                    raise ValueError('UNSAFE_ZIP_LINK')
                links[raw] = target
        base = main_root.split('/')
        for link, target in links.items():
            resolved = link.split('/')[:-1]
            todo = target.split('/')
            hops = 1
            while todo:
                part = todo.pop(0)
                if part in ('', '.'):
                    continue
                if part == '..':
                    if len(resolved) <= len(base):
                        raise ValueError('UNSAFE_ZIP_LINK')
                    resolved.pop()
                    continue
                resolved.append(part)
                current = '/'.join(resolved)
                if current in links:
                    hops += 1
                    if hops > 40:
                        raise ValueError('CYCLIC_ZIP_LINK')
                    resolved.pop()
                    todo = links[current].split('/') + todo
                elif current not in entries and current not in directories:
                    raise ValueError('DANGLING_ZIP_LINK')
                elif todo and current not in directories:
                    raise ValueError('DANGLING_ZIP_LINK')
            if resolved[:len(base)] != base:
                raise ValueError('UNSAFE_ZIP_LINK')
        def regular(n):
            item = z.getinfo(n)
            mode = (item.external_attr >> 16) & 0xffff
            return not item.is_dir() and item.file_size > 0 and stat.S_IFMT(mode) in (0, stat.S_IFREG)
        for n, bid in zip(mains + extensions, [MAIN, SHARE]):
            if not regular(n):
                raise ValueError('COMPONENT_PLIST')
            p = plistlib.loads(z.read(n))
            if not isinstance(p, dict):
                raise ValueError('COMPONENT_PLIST')
            exe = p.get('CFBundleExecutable')
            if p.get('CFBundleIdentifier') != bid or not isinstance(exe, str) or not exe or exe in ('.', '..') or '/' in exe or '\\' in exe:
                raise ValueError('COMPONENT_IDENTITY')
            exe_path = n.rsplit('/', 1)[0] + '/' + exe
            if exe_path not in names or not regular(exe_path):
                raise ValueError('COMPONENT_EXECUTABLE')
            if p.get('CFBundleShortVersionString') != version or p.get('CFBundleVersion') != build:
                raise ValueError(
                    'COMPONENT_RELEASE_VERSION %s short=%r build=%r expected=%s/%s'
                    % (bid, p.get('CFBundleShortVersionString'), p.get('CFBundleVersion'), version, build)
                )
            if bid == SHARE:
                extension = p.get('NSExtension')
                if not isinstance(extension, dict) or extension.get('NSExtensionPointIdentifier') != 'com.apple.share-services':
                    raise ValueError('EXTENSION_POINT')
        corrupt = z.testzip()
        if corrupt is not None:
            raise ValueError('IPA_CRC_FAILED')
        return True


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('ipa')
    args = parser.parse_args()
    check(args.ipa)
    version, build = expected_release()
    print(f'OWN_IPA_RELEASE=PASS; VERSION={version}; BUILD={build}')
    print('OWN_IPA_COMPONENTS=PASS_NOT_SIGNATURE_VERIFIED')

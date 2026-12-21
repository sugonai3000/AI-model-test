import argparse
import hashlib
import json
import re
import shutil
import tempfile
from pathlib import Path


def inventory(root):
    files = {}
    for path in sorted(root.rglob('*')):
        if path.is_symlink():
            raise ValueError(f'Unexpected link: {path}')
        if path.is_file() and not any(x.startswith('.') for x in path.relative_to(root).parts):
            digest = hashlib.sha256()
            with path.open('rb') as stream:
                for chunk in iter(lambda: stream.read(1048576), b''):
                    digest.update(chunk)
            files[path.relative_to(root).as_posix()] = [path.stat().st_size, digest.hexdigest()]
    if not any(size and Path(k).suffix.lower() != '.md' for k, (size, _) in files.items()):
        raise ValueError('No data files found. Check revision and file pattern.')
    return files


def main(fetch=None):
    catalog = json.loads((Path(__file__).resolve().parents[1] / 'catalog.json').read_text('utf8'))
    p = argparse.ArgumentParser()
    p.add_argument('dataset', help='alias or owner/repo')
    p.add_argument('--revision', required=True)
    p.add_argument('--output', required=True, type=Path)
    p.add_argument('--pattern', action='append')
    p.add_argument('--min-free-gib', type=float, default=0)
    p.add_argument('--check-only', action='store_true')
    p.add_argument('--sha256', help='expected digest for a single selected file')
    a = p.parse_args()
    entry = catalog.get(a.dataset.lower())
    repo = entry['dataset'] if isinstance(entry, dict) else (entry or a.dataset)
    if not re.fullmatch(r'[\w-][\w.-]*/[\w-][\w.-]*', repo) or not a.revision.strip():
        p.error('Use a catalog alias or owner/repo and an explicit revision')
    spec = dict(source='modelscope', dataset=repo, revision=a.revision, patterns=a.pattern)
    out = a.output.absolute()
    out.parent.mkdir(parents=True, exist_ok=True)
    free = shutil.disk_usage(out.parent).free / 2**30
    print(repo, a.revision, out, f'free={free:.2f} GiB')

    def verify(folder):
        files = inventory(folder / 'data')
        if a.sha256 and (len(files) != 1 or next(iter(files.values()))[1] != a.sha256.lower()):
            p.error('Expected exactly one file matching --sha256')
        return dict(spec, files=files)

    if out.exists():
        info = out / 'dataset_info.json'
        try:
            valid = info.is_file() and json.loads(info.read_text('utf8')) == verify(out)
        except (OSError, ValueError, json.JSONDecodeError):
            valid = False
        if not valid:
            p.error('Existing directory differs. Choose a new output path.')
        print('Verified local copy', out / 'data')
        return
    if a.check_only or free < a.min_free_gib:
        p.error('Missing local copy or insufficient free space')
    if fetch is None:
        from modelscope.hub.snapshot_download import dataset_snapshot_download as fetch
    with tempfile.TemporaryDirectory(dir=out.parent) as tmp:
        stage = Path(tmp) / 'snapshot'
        data = stage / 'data'
        data.mkdir(parents=True)
        fetch(dataset_id=repo, revision=a.revision, local_dir=str(data), allow_patterns=a.pattern)
        info = verify(stage)
        (stage / 'dataset_info.json').write_text(json.dumps(info, indent=2), encoding='utf8')
        if out.exists():
            p.error('Concurrent output detected')
        stage.rename(out)
        print(len(info['files']), 'files', out / 'data')


if __name__ == '__main__':
    main()

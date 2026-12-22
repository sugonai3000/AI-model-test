from validate import Path, tracked, validate, require
import zipfile

def payload(p):
    data = p.read_bytes()
    return data if p.suffix == '.pt' else data.replace(b'\r\n', b'\n')

skills = validate()
files = tracked()
Path('dist').mkdir(exist_ok=True)
for name,(d,m) in skills.items():
    paths = {p:p.relative_to(d) for p in files if p.is_relative_to(d)}
    for p in files:
        if p==Path('AGENTS.md') or p.parts[0]=='standards' or (p.parts[0]=='common' and p.name in m['common']):
            paths[p]=p
    if name in {"dataset-download", "dataset-synthesis"}:
        paths[Path("07-datasets/inspect_jsonl.py")] = Path("scripts/inspect_jsonl.py")
    dest = Path('dist')/(name+'-'+m['version']+'.zip')
    with zipfile.ZipFile(dest,'w',zipfile.ZIP_DEFLATED) as z:
        for src,rel in paths.items():
            item = zipfile.ZipInfo((Path(name)/rel).as_posix())
            item.create_system = 3
            item.external_attr = (0o100755 if src.suffix=='.sh' else 0o100644) << 16
            z.writestr(item, payload(src), compress_type=zipfile.ZIP_DEFLATED)
    with zipfile.ZipFile(dest) as z:
        require(not z.testzip() and len(set(z.namelist()))==len(paths),dest)
        for src,rel in paths.items():
            require(z.read((Path(name)/rel).as_posix())==payload(src),src)
print('Packaged',len(skills))

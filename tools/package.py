from validate import Path, tracked, validate, require
import zipfile

skills = validate()
files = tracked()
Path('dist').mkdir(exist_ok=True)
for name,(d,m) in skills.items():
    paths = {p:p.relative_to(d) for p in files if p.is_relative_to(d)}
    for p in files:
        if p==Path('AGENTS.md') or p.parts[0]=='standards' or (p.parts[0]=='common' and p.name in m['common']):
            paths[p]=p
    dest = Path('dist')/(name+'-'+m['version']+'.zip')
    with zipfile.ZipFile(dest,'w',zipfile.ZIP_DEFLATED) as z:
        for src,rel in paths.items():
            z.write(src,Path(name)/rel)
    with zipfile.ZipFile(dest) as z:
        require(not z.testzip() and len(set(z.namelist()))==len(paths),dest)
        for src,rel in paths.items():
            require(z.read((Path(name)/rel).as_posix())==src.read_bytes(),src)
print('Packaged',len(skills))

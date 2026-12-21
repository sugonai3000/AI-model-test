import os, re, subprocess, json, yaml
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
os.chdir(ROOT)

def tracked():
    return [Path(s) for s in subprocess.check_output(
        ['git','ls-files','-z']).decode().split('\0') if s]

def require(ok, message):
    if not ok:
        raise ValueError(str(message))

def inventory():
    files = set(tracked())
    skills = {}
    for p in sorted(files):
        if p.name != 'SKILL.md':
            continue
        d = p.parent
        name = d.name
        doc = p.read_text(encoding='utf-8-sig')
        fields = yaml.safe_load(doc.split('---',2)[1])
        require(doc.startswith('---') and fields['name']==name and fields['description'].strip(),p)
        require(re.fullmatch('[a-z0-9]+(-[a-z0-9]+)*',name) and name not in skills,p)
        require(d/'manifest.yaml' in files and d/'CHANGELOG.md' in files,d)
        m = yaml.safe_load((d/'manifest.yaml').read_text(encoding='utf8'))
        require(m['name']==name and m['category']==d.parent.name,d)
        require('maintainer' in m and isinstance(m['contributors'],list),d)
        require(re.fullmatch(r'\d+\.\d+\.\d+',m['version']) and
                '## '+m['version'] in (d/'CHANGELOG.md').read_text(encoding='utf8'),d)
        v = m['validation']
        require(v['status'] in ['pending','verified','failed'],d)
        if v['status']=='verified':
            require(v['verified_by'] and v['last_verified'] and v['evidence']
                    and d/v['evidence'] in files and (d/v['evidence']).is_relative_to(d),f'{name} 缺少验证证据')
        for dep in m['common']:
            require(Path(dep).name==dep and Path('common')/dep in files,dep)
        skills[name]=(d,m)
    require(skills,'无技能')
    return skills

def validate():
    for p in tracked():
        require(not p.is_symlink() and p.is_file(),p)
        if p.suffix=='.pt':
            continue
        s = p.read_text(encoding='utf-8-sig')
        require(not re.search(r'(?i)-----BEGIN (?:RSA |OPENSSH )?PRIVATE KEY|gh[pousr]_[a-z0-9]{30}|github_pat_[a-z0-9_]{30}|(?:password|passwd|api_key|secret|access_token)\s*[:=]\s*["\x27]?[a-z0-9./+-]{6}',s),f'疑似凭据 {p}')
        if p.suffix in ('.yaml','.yml'):
            yaml.safe_load(s)
        if p.suffix=='.json':
            json.loads(s)
        if p.suffix=='.py':
            compile(s,str(p),'exec')
        if p.suffix in ('.sh','.env') or p.name.endswith('.env.example'):
            subprocess.run([os.getenv('BC','bash'),'-n'],input=s.encode(),check=True)
        if p.suffix=='.md':
            for link in re.findall(r'\]\(([^)# ]+)',s):
                if '://' not in link:
                    require((p.parent/link).exists(),f'{p} -> {link}')
    return inventory()

if __name__=='__main__':
    print('Validated',len(validate()))

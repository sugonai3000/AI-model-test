import subprocess,sys
from validate import Path,inventory,tracked,require

skills=inventory()
rows=['| 分类 | Skill | 版本 | 脚本 | 维护人 | 随包验证 |','|---|---|---|---:|---|---|']
files=tracked()
for name,(d,m) in skills.items():
    n=sum(p.is_relative_to(d) and p.suffix in ('.sh','.py') for p in files)
    rows.append(f"| {m['category']} | [{name}]({d.as_posix()}/SKILL.md) | {m['version']} | {n} | {m['maintainer'] or '待认领'} | {m['validation']['status']} |")
summary=f"{len(skills)} 个 Skill · {sum('model' in m for d,m in skills.values())} 个模型入口 · {sum(m['validation']['status']=='verified' for d,m in skills.values())} 个版本附有复测记录"
page=Path('README.md')
old=page.read_text(encoding='utf-8-sig')
new=old.split('<!-- inventory -->')[0]+'<!-- inventory -->\n\n'+summary+'\n\n'+'\n'.join(rows)+'\n'
if '--write' in sys.argv:
    page.write_bytes(new.encode())
if '--check' in sys.argv:
    require(new==old,'请运行 python tools/statistics.py --write')
print(summary)
subprocess.run(['git','shortlog','-sn','HEAD'],check=True)

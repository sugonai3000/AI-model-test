import json, sys, re, zipfile
from pathlib import Path
from xml.etree import ElementTree as ET

def read(path):
    if path.suffix.lower() != '.docx':
        return path.read_text(encoding='utf-8-sig')
    with zipfile.ZipFile(path) as z:
        root = ET.fromstring(z.read('word/document.xml'))
    return '\n'.join(''.join('\n' if t.tag.endswith(('}br','}cr')) else t.text or '' for t in p.iter() if t.tag.endswith(('}t','}br','}cr'))) for p in root.findall('.//{*}p'))

def check(text, expected):
    rows, models = {}, set()
    for line in re.sub(r'\x1b\[[0-9;]*m','',text).splitlines():
        parts = [x.strip() for x in line.split('│')[1:-1]]
        if len(parts) != 6 or parts[1].lower() != 'mmlu-pro':
            continue
        model, _, metric, key, size, score = parts
        models.add(model)
        if not metric.lower().startswith('accuracy') or not re.fullmatch(r'\d+(?:\.\d+)?%',score):
            raise ValueError('unexpected metric or score')
        value = dict(n=int(size),percent=float(score[:-1]))
        if value['n'] <= 0 or value['percent'] > 100 or rows.setdefault(key,value) != value:
            raise ValueError('invalid or conflicting row '+key)
    total = rows.pop('OVERALL',None)
    if len(models)!=1 or len(rows)!=14 or not total or total['n']!=expected or sum(x['n'] for x in rows.values())!=expected:
        raise ValueError('check model, subjects and test count')
    avg = sum(x['n']*x['percent'] for x in rows.values())/expected
    if abs(avg-total['percent']) > 0.100001:
        raise ValueError('weighted accuracy mismatch for one-decimal table')
    return dict(model=models.pop(),overall=total,subjects=rows)


def multi(text, expected):
    groups = {}
    for line in text.splitlines():
        cells = line.split('│')
        if len(cells)>2 and cells[2].strip().lower()=='mmlu-pro':
            groups.setdefault(cells[1].strip(), []).append(line)
    if not groups:
        raise ValueError('no MMLU-Pro tables')
    return [check(chr(10).join(rows),expected) for rows in groups.values()]

if __name__=='__main__':
    fn = multi if '--multi' in sys.argv else check
    print(json.dumps(fn(read(Path(sys.argv[1])),int(sys.argv[2])),indent=2))

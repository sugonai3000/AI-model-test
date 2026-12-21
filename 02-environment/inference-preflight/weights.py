import sys,json
from pathlib import Path
root=Path(sys.argv[1]).resolve()
def read(name):
    return json.loads((root/name).read_text(encoding='utf8'))
cfg=read('config.json')
parts=set(read('model.safetensors.index.json')['weight_map'].values())
if not parts:
    sys.exit('empty index')
for name in sorted(parts):
    if Path(name).is_absolute() or '..' in Path(name).parts:
        sys.exit('invalid shard path')
    with (root/name).open('rb') as f:
        if not f.read(1):
            sys.exit('empty shard '+name)
print(len(parts),cfg.get('model_type'),cfg.get('quantization_config'))

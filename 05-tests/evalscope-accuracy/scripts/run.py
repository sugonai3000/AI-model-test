import argparse, os, json, subprocess, tempfile
from pathlib import Path
from importlib.metadata import version

p = argparse.ArgumentParser()
p.add_argument('mode', choices=['plan','smoke','full'], nargs='?', default='plan')
mode = p.parse_args().mode
env = os.environ
cfg = json.loads(env.get('GENERATION_CONFIG','{}'))
if not isinstance(cfg, dict):
    p.error('GENERATION_CONFIG must be an object')
cfg['max_tokens'] = int(env['MAX_TOKENS'])
if min(cfg['max_tokens'], int(env['BATCH'])) < 1:
    p.error('positive limits required')
data = Path(env['DATA_PATH']).resolve()
cmd = ['evalscope','eval','--eval-type',env.get('EVAL_TYPE','openai_api'),'--model',env['MODEL'],
       '--api-url',env['API_URL'],'--datasets',env['DATASET'],
       '--dataset-args',json.dumps({env['DATASET']:{env.get('DATA_KEY','dataset_id'):str(data)}}),
       '--generation-config',json.dumps(cfg),'--eval-batch-size',env['BATCH']]
if mode != 'full':
    cmd += ['--limit','2']
print(json.dumps(cmd), flush=True)
if mode == 'plan':
    raise SystemExit()
if not data.is_dir():
    p.error('dataset directory missing')
v = version('evalscope')
out = Path(tempfile.mkdtemp(prefix=mode+'-',dir='.')).resolve()
print(out, flush=True)
(out/'manifest.json').write_text(json.dumps(dict(argv=cmd,evalscope=v)),encoding='utf8')
with (out/'run.log').open('wb') as log:
    rc = subprocess.run(cmd,cwd=out,stdout=log,stderr=subprocess.STDOUT).returncode
(out/'exit.txt').write_text(str(rc))
raise SystemExit(rc)

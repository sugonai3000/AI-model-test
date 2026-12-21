"""Runs inside an existing Linux container (standard library only)."""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import socket
import subprocess
import sys


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def ports_free(ports):
    opened = []
    try:
        for port in ports:
            sock = socket.socket()
            opened.append(sock)
            try:
                sock.bind(('0.0.0.0', port))
            except OSError as exc:
                raise RuntimeError(f'port {port} unavailable: {exc}') from exc
    finally:
        for sock in opened:
            sock.close()


def no_existing_launcher():
    for proc in Path('/proc').iterdir():
        if not proc.name.isdigit() or int(proc.name) == os.getpid():
            continue
        try:
            args = (proc / 'cmdline').read_bytes().split(b'\0')
        except (FileNotFoundError, ProcessLookupError, PermissionError):
            continue
        if any(x in args for x in (b'sglang.launch_server', b'sglang_router.launch_router', b'sglang.launch_server.py')):
            raise RuntimeError(f'existing model/router launcher PID {proc.name}; will not start another')


def preflight(job):
    env, role = job['env'], job['role']
    no_existing_launcher()
    ports_free(job['ports'])
    subprocess.run(['bash', '-n'], input=job['script'].encode(), check=True, timeout=10)
    python_env = {k: v for k, v in os.environ.items() if k not in ('PYTHONPATH', 'PYTHONHOME')}
    if role == 'router':
        subprocess.run(['python3', '-c', 'import importlib.util as i; assert i.find_spec("sglang_router.launch_router")'],
                       env=python_env, check=True, timeout=20)
    else:
        addresses = json.loads(subprocess.check_output(['ip', '-j', '-4', 'addr', 'show', 'dev', env['SOCKET_IFNAME']], timeout=10))
        require(any(x['local'] == env['HOST'] for link in addresses for x in link.get('addr_info', []) if x['family'] == 'inet'),
                f"{env['HOST']} is not on {env['SOCKET_IFNAME']}")
        for device in env['IB_DEVICES'].split(','):
            require((Path('/sys/class/infiniband') / device).is_dir(), f'RDMA device missing: {device}')
        model = Path(env['MODEL_PATH'])
        cfg_sha = sha(model / 'config.json')
        require(cfg_sha == job['model_sha'], f'model config SHA mismatch: {cfg_sha}')
        require(any(p.is_file() and os.access(p, os.R_OK) for p in model.glob('*.safetensors')), 'no readable model weight shard (*.safetensors)')
        print('model config SHA256', cfg_sha, flush=True)
        tune = Path('/opt/glm53/tuning/accepted.config')
        print('accepted.config SHA256', sha(tune), flush=True)
        for path in ('/opt/glm53/blas/lib/hipblaslt/library_gfx938', '/opt/glm53/tuning/rocblas/library_gpu6'):
            require(Path(path).is_dir() and any(Path(path).iterdir()), f'missing/empty tuned BLAS directory: {path}')
        if role == 'prefill':
            hyhal = Path('/opt/hyhal/lib/libhsa-runtime64.so.1')
            require(hyhal.is_file() and os.access(hyhal, os.R_OK), f'missing/unreadable {hyhal}')
        module = importlib.util.find_spec('sglang')
        require(module is not None and module.origin, 'sglang module not found')
        server_args = Path(module.origin).parent / 'srt/server_args.py'
        args = server_args.read_text(encoding='utf-8')
        flags = ['extra_metric_labels', 'enable_dsa_cache_layer_split' if role == 'prefill' else 'disaggregation_decode_enable_radix_cache']
        require(all(flag + ':' in args for flag in flags), 'sglang fork missing expected capabilities: ' + ', '.join(flags))
        print('server_args SHA256', sha(server_args), flush=True)
        # Match the production launchers' effective HIP visibility for this check.
        python_env['HIP_VISIBLE_DEVICES'] = '0,1,2,3'
        subprocess.run(['python3', '-c', 'import torch; n=torch.cuda.device_count(); print("torch",torch.__version__,"HIP",torch.version.hip,"visible GPUs",n); assert torch.version.hip and n==4'],
                       env=python_env, check=True, timeout=45)
    print('PREFLIGHT_OK', job['role'], socket.gethostname(), flush=True)


def launch(job):
    # Recheck immediate conflicts immediately before staging. Never overwrite a run.
    no_existing_launcher()
    ports_free(job['ports'])
    os.umask(0o077)
    root = Path(job['run_path'])
    root.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    root.mkdir(mode=0o700)
    script = root / 'launch.sh'
    script.write_text(job['script'], encoding='utf-8')
    (root / 'launch-env.json').write_text(json.dumps(job['env'], indent=2) + '\n', encoding='utf-8')
    with (root / 'service.log').open('xb') as log:
        proc = subprocess.Popen(['bash', str(script)], cwd=root, env={**os.environ, **job['env']},
                                stdin=subprocess.DEVNULL, stdout=log, stderr=log, start_new_session=True)
    (root / 'launcher.pid').write_text(str(proc.pid) + '\n', encoding='utf-8')
    print(f'DISPATCHED pid={proc.pid} log={root}/service.log', flush=True)


def verify_argv(job):
    root = Path(job['run_path'])
    pid = int((root / 'launcher.pid').read_text())
    args = (Path('/proc') / str(pid) / 'cmdline').read_bytes().decode().rstrip('\0').split('\0')
    require('sglang.launch_server' in args, f'PID {pid}: no live SGLang launcher')
    env = job['env']
    expected = {'--node-rank': env['NODE_RANK'], '--port': env['PORT'],
                '--dist-init-addr': f"{env['DIST_INIT_HOST']}:{env['DIST_PORT']}",
                '--model-path': env['MODEL_PATH'], '--disaggregation-mode': job['role'],
                '--disaggregation-transfer-backend': 'mooncake', '--disaggregation-ib-device': env['IB_DEVICES'],
                '--extra-metric-labels': env['EXTRA_METRIC_LABELS']}
    for flag, value in expected.items():
        require(flag in args and args.index(flag) + 1 < len(args) and args[args.index(flag) + 1] == value,
                f'PID {pid}: launcher argv mismatch: {flag}')
    print('ARGV_OK', job['slot'], pid, flush=True)


def log_tail(job):
    root = Path(job['run_path'])
    subprocess.run(['tail', '-n', str(job['lines']), '--', str(root / 'service.log')], check=True)


if __name__ == '__main__':
    {'preflight': preflight, 'launch': launch, 'logs': log_tail, 'argv': verify_argv}[sys.argv[1]](json.load(sys.stdin))

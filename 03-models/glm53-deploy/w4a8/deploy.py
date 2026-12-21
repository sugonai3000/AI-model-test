#!/usr/bin/env python3
"""Deploy into explicitly selected existing Pods; no Kubernetes resources are created or deleted."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone, timedelta
from ipaddress import IPv4Address
import json
from pathlib import Path, PurePosixPath
import re
import secrets
import subprocess
import sys
import time

HERE = Path(__file__).resolve().parent
GROUPS = {'p0': 2, 'p1': 2, 'p2': 2, 'd0': 4, 'router': 1}
NAMES = re.compile(r'[a-z0-9](?:[a-z0-9.-]*[a-z0-9])?\Z')
LABEL = re.compile(r'[A-Za-z0-9_.-]+\Z')
RUN_ID = re.compile(r'pd-[0-9]{8}_[0-9]{6}-[0-9a-f]{8}\Z')
CST = timezone(timedelta(hours=8))


def need(ok, message):
    if not ok:
        raise ValueError(message)


def dump(obj):
    return json.dumps(obj, ensure_ascii=False, indent=2) + '\n'


def read(path):
    return json.loads(Path(path).read_text(encoding='utf-8-sig'))


def valid_ip(addr):
    ip = IPv4Address(addr)
    need(not (ip.is_unspecified or ip.is_multicast or ip.is_loopback or ip.is_link_local), f'not a service IPv4: {addr}')
    return str(ip)


def load(path):
    c = read(path)
    for field in ('context', 'namespace', 'cluster'):
        value = c[field]
        need(isinstance(value, str) and value and value == value.strip(), f'fill {field}')
    need(NAMES.fullmatch(c['namespace']), 'invalid namespace')
    for field in ('cluster', 'task_group_prefix'):
        need(LABEL.fullmatch(c[field]), f'invalid {field}')
    need(re.fullmatch(r'[0-9a-f]{64}', c['model_config_sha256']), 'pin the model config.json SHA-256')
    for field in ('model_path', 'pod_run_base'):
        value = PurePosixPath(c[field])
        need(value.is_absolute() and len(value.parts) > 1 and '..' not in value.parts, f'invalid {field}')
    ports = c['ports']
    need(set(ports) == {'prefill', 'decode', 'router', 'dist', 'bootstrap'} and
         all(type(v) is int and 1 <= v <= 65535 for v in ports.values()) and len(set(ports.values())) == 5,
         'ports must be five distinct integers 1–65535')
    need(LABEL.fullmatch(c['socket_interface']), 'invalid socket_interface')
    need(c['rdma_devices'] == [f'shca_{i}' for i in range(5)], 'this 3P1D profile expects shca_0 through shca_4 in order')
    need(set(c['groups']) == set(GROUPS), 'groups must be p0/p1/p2/d0/router')
    names = []
    for name, nranks in GROUPS.items():
        ranks = c['groups'][name]
        need(isinstance(ranks, list) and len(ranks) == nranks, f'{name} must have {nranks} Pods in rank order')
        for r, entry in enumerate(ranks):
            for field in ('pod', 'container'):
                need(NAMES.fullmatch(entry[field]), f'invalid {name}/{r} {field}')
            if entry.get('address'):
                valid_ip(entry['address'])
            if entry.get('metric_node'):
                need(LABEL.fullmatch(entry['metric_node']), f'invalid {name}/{r} metric_node')
            if entry.get('socket_interface'):
                need(LABEL.fullmatch(entry['socket_interface']), f'invalid {name}/{r} socket_interface')
            names.append(entry['pod'])
    need(len(set(names)) == len(names), '11 distinct Pods are required')
    return c


def kube(c, args, payload=None, timeout=75):
    cmd = ['kubectl', '--context', c['context'], '--namespace', c['namespace'], *args]
    p = subprocess.run(cmd, input=None if payload is None else dump(payload).encode('utf-8'),
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout)
    out = p.stdout.decode('utf-8', errors='replace')
    err = p.stderr.decode('utf-8', errors='replace')
    if p.returncode:
        raise RuntimeError(f"kubectl {args[0]} (exit {p.returncode}):\n{out}{err}".rstrip())
    return out + err if args[0] == 'exec' else out


def resolve(c):
    entries = [x for ranks in c['groups'].values() for x in ranks]
    data = kube(c, ['get', 'pod', *(e['pod'] for e in entries), '-o', 'json', '--request-timeout=15s'], timeout=25)
    pods = {p['metadata']['name']: p for p in json.loads(data)['items']}
    actual = {}
    for name in GROUPS:
        actual[name] = []
        for entry in c['groups'][name]:
            pod = pods[entry['pod']]
            status = pod['status']
            state = next((x for x in status.get('containerStatuses', []) if x['name'] == entry['container']), {})
            where = f"{entry['pod']}/{entry['container']}"
            need(not pod['metadata'].get('deletionTimestamp') and status['phase'] == 'Running' and
                 state.get('state', {}).get('running') is not None, f'container is not running: {where}')
            node = pod['spec']['nodeName']
            if entry.get('expected_node'):
                need(entry['expected_node'] == node, f'{where}: expected node {entry["expected_node"]}, got {node}')
            if entry.get('expected_image_id'):
                need(entry['expected_image_id'] == state.get('imageID'), f'{where}: imageID pin mismatch')
            address = valid_ip(entry.get('address') or status['podIP'])
            actual[name].append({**entry, 'address': address, 'pod_ip': status['podIP'],
                                 'node': node, 'uid': pod['metadata']['uid'],
                                 'image_id': state['imageID'], 'image': state['image'], 'container_id': state['containerID']})
    addresses = [entry['address'] for ranks in actual.values() for entry in ranks]
    need(len(set(addresses)) == len(addresses), 'all service addresses must be distinct')
    nodes = [e['node'] for name, ranks in actual.items() if name != 'router' for e in ranks]
    need(len(set(nodes)) == len(nodes), 'historical 3P1D profile requires 10 distinct worker nodes (4 DCUs per worker Pod)')
    return actual


def make_plan(c, actual):
    now = datetime.now(CST)
    run_id = now.strftime('pd-%Y%m%d_%H%M%S-') + secrets.token_hex(4)
    run_path = str(PurePosixPath(c['pod_run_base']) / run_id)
    prefix = now.strftime('%Y%m%d%H%M%S_') + c['task_group_prefix'] + '_' + run_id.rsplit('-', 1)[-1]
    ports = c['ports']
    rdma = ','.join(c['rdma_devices'])
    jobs, workers = [], []
    for name in GROUPS:
        role = 'router' if name == 'router' else ('decode' if name == 'd0' else 'prefill')
        port = ports[role]
        master = actual[name][0]['address']
        for rank, entry in enumerate(actual[name]):
            env = {'PORT': str(port)}
            check_ports = [port]
            if role != 'router':
                node_label = entry.get('metric_node') or entry['node']
                need(LABEL.fullmatch(node_label), f'{entry["pod"]}: fill metric_node with a label-safe alias')
                labels = dict(cluster=c['cluster'], task_group=prefix, task_id=f'{prefix}_{name}',
                              model='glm5.3_w4a8', framework='sglang', role=role, node=node_label,
                              service_instance=name, start_time=now.strftime('%Y%m%d%H%M'))
                env.update(NODE_RANK=str(rank), HOST=entry['address'], DIST_INIT_HOST=master, DIST_PORT=str(ports['dist']),
                           MODEL_PATH=c['model_path'], SOCKET_IFNAME=entry.get('socket_interface') or c['socket_interface'],
                           IB_DEVICES=rdma, EXTRA_METRIC_LABELS=json.dumps(labels, separators=(',', ':')))
                if role == 'prefill':
                    env['BOOTSTRAP_PORT'] = str(ports['bootstrap'])
                if rank == 0:
                    check_ports.append(ports['dist'])
                    if role == 'prefill':
                        check_ports.append(ports['bootstrap'])
                    workers.append(dict(instance=name, url=f'http://{master}:{port}', role=role,
                                        host=master, bootstrap=ports['bootstrap'], labels=labels))
            else:
                for w in workers:
                    env[w['instance'].upper() + '_URL'] = w['url']
                    if w['role'] == 'prefill':
                        env[w['instance'].upper() + '_BOOTSTRAP'] = str(w['bootstrap'])
            jobs.append(dict(slot=f'{name}-r{rank}', role=role, target=entry, env=env,
                             ports=check_ports, run_path=run_path, model_sha=c['model_config_sha256']))
    return dict(run=run_id, config=c, actual=actual, jobs=jobs,
                readiness=dict(workers=workers, router_url=f'http://127.0.0.1:{ports["router"]}',
                               model=c['model_path'], rdma_devices=rdma),
                endpoint=f'http://{actual["router"][0]["address"]}:{ports["router"]}')


def remote(c, job, helper, mode, payload, timeout=90):
    target = job['target']
    script = (HERE / helper).read_text(encoding='utf-8-sig')
    return kube(c, ['exec', '-i', target['pod'], '-c', target['container'], '--',
                    'python3', '-I', '-B', '-c', script, mode], payload, timeout)


def job_action(c, job, action, lines=100):
    payload = {**job, 'lines': lines}
    if action in ('preflight', 'launch'):
        payload['script'] = (HERE / f'launch/{job["role"]}.sh').read_text(encoding='utf-8-sig')
    return remote(c, job, 'pod_action.py', action, payload)


def fanout(c, jobs, action, run_dir=None):
    def execute(job):
        ok = True
        try:
            result = job_action(c, job, action)
        except Exception as exc:
            result, ok = str(exc) + '\n', False
        if run_dir:
            (run_dir / f'{action}-{job["slot"]}.log').write_text(result, encoding='utf-8')
        return job['slot'], ok, result
    with ThreadPoolExecutor(max_workers=len(jobs)) as pool:
        results = list(pool.map(execute, jobs))
    for slot, ok, result in results:
        print(f'[{slot}] {"OK" if ok else "FAIL"}\n{result.rstrip()}', flush=True)
    need(all(x[1] for x in results), f'{action} did not pass all slots; inspect output/logs. No automatic second launch.')


def identity(c, plan):
    need(resolve(c) == plan['actual'], 'Pod/UID/IP/node/image/container changed; stop and inspect a fresh plan')


def verify_phase(plan, mode, run_dir):
    output = remote(plan['config'], plan['jobs'][-1], 'validate_service.py', mode,
                    plan['readiness'], timeout=160 if mode == 'smoke' else 35)
    print(output.strip(), flush=True)
    with (run_dir / f'verify-{mode}.log').open('a', encoding='utf-8') as f:
        f.write(output)


def wait_phase(plan, mode, run_dir, limit):
    end = time.monotonic() + limit
    while True:
        try:
            verify_phase(plan, mode, run_dir)
            return
        except (RuntimeError, subprocess.TimeoutExpired) as exc:
            msg = f'[{mode} waiting] {exc}'
            with (run_dir / f'verify-{mode}.log').open('a', encoding='utf-8') as log:
                log.write(msg + '\n')
            print(msg, flush=True)
            if time.monotonic() >= end:
                raise RuntimeError(f'{mode} not ready within {limit}s; collect logs; do not launch again') from exc
            time.sleep(min(15, max(0, end - time.monotonic())))


def acceptance(plan, run_dir, router_wait):
    wait_phase(plan, 'router', run_dir, router_wait)
    verify_phase(plan, 'smoke', run_dir)
    verify_phase(plan, 'metrics', run_dir)
    identity(plan['config'], plan)
    print(f'3P1D_READY {plan["endpoint"]}', flush=True)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('command', nargs='?', default='plan', choices=('plan', 'preflight', 'start', 'verify', 'logs'))
    p.add_argument('--config', default='topology.json')
    p.add_argument('--runs-dir', type=Path, default=Path('runs'))
    p.add_argument('--offline', action='store_true', help='only validate config/substitute sample IPs; with plan only')
    p.add_argument('--yes', action='store_true', help='required for explicit start')
    p.add_argument('--run', help='existing run ID for verify/logs')
    p.add_argument('--slot', help='slot for logs, e.g. d0-r2')
    p.add_argument('--lines', type=int, default=120)
    p.add_argument('--worker-wait', type=int, default=2400)
    p.add_argument('--router-wait', type=int, default=600)
    a = p.parse_args()
    need(a.worker_wait > 0 and a.router_wait > 0 and 1 <= a.lines <= 10000, 'invalid wait/log limit')
    need(not a.offline or a.command == 'plan', '--offline is only for plan')
    if a.command in ('verify', 'logs'):
        need(a.run and RUN_ID.fullmatch(a.run), 'supply --run with an existing run ID')
        run_dir = a.runs_dir / a.run
        plan = read(run_dir / 'resolved.json')
        identity(plan['config'], plan)
        if a.command == 'logs':
            jobs = [j for j in plan['jobs'] if j['slot'] == a.slot]
            need(len(jobs) == 1, 'supply --slot (p0-r0 … d0-r3, router-r0)')
            print(job_action(plan['config'], jobs[0], 'logs', a.lines), end='')
        else:
            fanout(plan['config'], plan['jobs'][:-1], 'argv', run_dir)
            verify_phase(plan, 'workers', run_dir)
            acceptance(plan, run_dir, a.router_wait)
        return
    c = load(a.config)
    if a.command == 'start':
        need(a.yes, 'start requires --yes, after confirming all targets are dedicated and idle')
    if a.offline:
        actual = {}
        n = 0
        for name in GROUPS:
            actual[name] = []
            for entry in c['groups'][name]:
                n += 1
                actual[name].append({**entry, 'address': entry.get('address') or f'192.0.2.{n}',
                                     'node': entry.get('expected_node') or f'preview-node-{n}'})
        print('Offline preview only: no cluster query or start.', file=sys.stderr)
    else:
        need(not any(x.startswith('replace-') for x in [c['context'], c['namespace'], *(e[f] for ranks in c['groups'].values()
                 for e in ranks for f in ('pod', 'container'))]), 'replace all kube context / Pod / container placeholders')
        actual = resolve(c)
    plan = make_plan(c, actual)
    if a.command == 'plan':
        print(dump(plan), end='')
    elif a.command == 'preflight':
        fanout(c, plan['jobs'], 'preflight')
        identity(c, plan)
        print('PREFLIGHT_OK; no service started.')
    else:
        run_dir = a.runs_dir / plan['run']
        run_dir.mkdir(parents=True, mode=0o700)
        (run_dir / 'resolved.json').write_text(dump(plan), encoding='utf-8')
        print(f"RUN_ID={plan['run']} snapshot={run_dir / 'resolved.json'} pod_logs={plan['jobs'][0]['run_path']}", flush=True)
        fanout(c, plan['jobs'], 'preflight', run_dir)
        identity(c, plan)
        fanout(c, plan['jobs'][:-1], 'launch', run_dir)
        wait_phase(plan, 'workers', run_dir, a.worker_wait)
        identity(c, plan)
        fanout(c, plan['jobs'][:-1], 'argv', run_dir)
        fanout(c, plan['jobs'][-1:], 'launch', run_dir)
        acceptance(plan, run_dir, a.router_wait)


if __name__ == '__main__':
    try:
        main()
    except KeyboardInterrupt:
        sys.exit('Interrupted. Previously dispatched processes are not automatically stopped; inspect the run logs.')
    except (RuntimeError, ValueError, KeyError, OSError, subprocess.TimeoutExpired) as exc:
        sys.exit(f'ERROR: {exc}')

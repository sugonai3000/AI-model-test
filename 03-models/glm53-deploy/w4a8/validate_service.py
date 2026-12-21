"""Cluster-local readiness and streaming PD smoke test; executed on the Router Pod."""
from concurrent.futures import ThreadPoolExecutor
import json
import socket
import sys
from urllib.request import Request, ProxyHandler, build_opener


def check(condition, message):
    if not condition:
        raise RuntimeError(message)


def http(url, timeout=8, payload=None):
    opener = build_opener(ProxyHandler({}))
    request = Request(url, data=json.dumps(payload).encode() if payload is not None else None,
                      headers={'Content-Type': 'application/json'} if payload is not None else {})
    response = opener.open(request, timeout=timeout)
    if response.status != 200:
        response.close()
        raise RuntimeError(f'{url}: HTTP {response.status}')
    return response


def body(url, timeout=8):
    with http(url, timeout) as response:
        return response.read()


def workers(state):
    def single(w):
        p = w['role'] == 'prefill'
        body(w['url'] + '/health')
        args = json.loads(body(w['url'] + '/server_info'))
        args = args.get('server_args', args)
        expected = dict(disaggregation_mode=w['role'], disaggregation_transfer_backend='mooncake',
                        disaggregation_ib_device=state['rdma_devices'], tp_size=8 if p else 16,
                        ep_size=8 if p else 16, nnodes=2 if p else 4)
        expected.update({'attn_cp_size': 8} if p else {'dp_size': 16, 'disaggregation_decode_enable_radix_cache': True})
        for k, v in expected.items():
            check(args.get(k) == v, f"{w['url']} {k} expected {v!r}, got {args.get(k)!r}")
        if args.get('extra_metric_labels') is not None:
            check(args['extra_metric_labels'] == w['labels'], f"{w['url']}: server_info labels differ")
        if p:
            with socket.create_connection((w['host'], w['bootstrap']), timeout=3):
                pass
        return (w['instance'], w['url'])

    with ThreadPoolExecutor(max_workers=4) as pool:
        print('WORKERS_READY', list(pool.map(single, state['workers'])), flush=True)


def router(state):
    url = state['router_url']
    body(url + '/health')
    ws = json.loads(body(url + '/workers'))['workers']
    expected = {w['url']: w['role'] for w in state['workers']}
    got = {w['url'].rstrip('/'): w['worker_type'] for w in ws
           if w['is_healthy'] is True and w['model_id'] == state['model']}
    check(len(ws) == len(expected) and got == expected, f'expected healthy matching 3P1D {expected}, got {ws}')
    print('ROUTER_READY', got, flush=True)


def stream_smoke(state):
    req = {'text': 'What is two plus three? Answer briefly.', 'stream': True,
           'sampling_params': {'temperature': 0, 'max_new_tokens': 24}}
    count, text, finish, chunks, done = 0, False, None, 0, False
    with http(state['router_url'] + '/generate', timeout=120, payload=req) as response:
        check('text/event-stream' in response.headers.get('Content-Type', ''), 'response was not SSE')
        for line in response:
            if not line.startswith(b'data:'):
                continue
            raw = line[5:].strip()
            if raw == b'[DONE]':
                done = True
                break
            obj = json.loads(raw)
            check(isinstance(obj, dict) and not obj.get('error'), f'error in PD stream: {obj}')
            chunks += 1
            text = text or bool(obj.get('text'))
            meta = obj.get('meta_info') or {}
            count = max(count, meta.get('completion_tokens', 0))
            if meta.get('finish_reason'):
                finish = meta['finish_reason'].get('type')
    check(done and text and count > 0 and finish in ('length', 'stop'),
          f'incomplete generation: done={done}, text={text}, tokens={count}, finish={finish}')
    print('PD_STREAM_OK', json.dumps(dict(chunks=chunks, completion_tokens=count, finish=finish)), flush=True)


def metrics(state):
    def single(w):
        data = body(w['url'] + '/metrics', timeout=15).decode('utf-8')
        fragments = [f'{k}={json.dumps(v)}' for k, v in w['labels'].items()]
        check(any(not line.startswith('#') and all(x in line for x in fragments) for line in data.splitlines()),
              f"{w['url']}: no metric series with all expected rank-0 labels")
        return w['instance']
    with ThreadPoolExecutor(max_workers=4) as pool:
        print('METRIC_LABELS_OK', list(pool.map(single, state['workers'])), flush=True)


if __name__ == '__main__':
    {'workers': workers, 'router': router, 'smoke': stream_smoke, 'metrics': metrics}[sys.argv[1]](json.load(sys.stdin))

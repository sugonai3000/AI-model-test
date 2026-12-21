import argparse
import hashlib
import json
import random
import shlex
import tempfile
from decimal import Decimal
from pathlib import Path


def main():
    p = argparse.ArgumentParser()
    p.add_argument('--tokens', type=int, nargs='+', required=True)
    p.add_argument('--count', type=int, required=True)
    p.add_argument('--prefix', type=Decimal, default=Decimal(0))
    p.add_argument('--seed', type=int, default=42)
    p.add_argument('--target', type=int, default=1024)
    p.add_argument('--context', type=int, required=True)
    p.add_argument('--tokenizer', type=Path)
    p.add_argument('--output', type=Path)
    p.add_argument('--chat', action='store_true')
    p.add_argument('--format', choices=['prompt', 'gsm8k'], default='prompt')
    p.add_argument('--ais-model', help='print AISBench tokenid command only')
    a = p.parse_args()
    if min(*a.tokens, a.target, a.count) < 1 or a.count < len(a.tokens):
        p.error('Positive sizes and at least one sample per length required')
    if not a.prefix.is_finite() or not 0 <= a.prefix < 1 or max(a.tokens) + a.target > a.context:
        p.error('Invalid prefix fraction or context overflow')
    shared = int(min(a.tokens) * a.prefix)
    if a.ais_model:
        if len(a.tokens) != 1 or a.chat or a.count > 1048576:
            p.error('AISBench tokenid requires a single length, no chat and <=1048576 requests')
        print(shlex.join(['ais_bench', '--models', a.ais_model, '--datasets', 'synthetic_gen_tokenid',
                          '--mode', 'perf', '--request-count', str(a.count),
                          '--tokenid-config-request-size', str(a.tokens[0]),
                          '--tokenid-config-prefix-len', str(shared), '--max-out-len', str(a.target)]))
        return
    if not a.tokenizer or not a.tokenizer.is_dir() or not a.output or a.output.exists():
        p.error('Supply a local tokenizer directory and new output directory')
    from transformers import AutoTokenizer
    tok = AutoTokenizer.from_pretrained(str(a.tokenizer), local_files_only=True, trust_remote_code=False)
    rng = random.Random(a.seed)
    words = 'alpha beta gamma delta red blue green white yellow sky moon lake day night water sun stone river flower road cloud bird tree fire wind train car music book garden summer winter'.split()
    special = set(tok.all_special_ids)

    def encode(text):
        return tok.encode(text, add_special_tokens=False)

    def draw(size):
        if size <= 0:
            return []
        return encode(rng.choice(['', ' ']) + ' '.join(rng.choices(words, k=size+4)))[:size]

    prefix = draw(shared)
    if special.intersection(prefix) or len(prefix) != shared:
        p.error('Tokenizer cannot encode shared prefix using this vocabulary')
    seen = set()
    digest = hashlib.sha256()
    first = None
    common = None
    low, high = a.context, 0
    a.output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=a.output.parent) as tmp:
        stage = Path(tmp) / 'result'
        stage.mkdir()
        with (stage / 'samples.jsonl').open('xb') as out:
            for i in range(a.count):
                size = a.tokens[i % len(a.tokens)]
                for _ in range(64):
                    ids = prefix + draw(size - shared)
                    if len(ids) != size or special.intersection(ids):
                        continue
                    if i == 1 and ids[shared] == first[shared]:
                        continue
                    text = tok.decode(ids, clean_up_tokenization_spaces=False)
                    key = hashlib.sha256(text.encode()).digest()
                    if key not in seen and encode(text) == ids:
                        break
                else:
                    p.error(f'Row {i+1}: cannot produce unique stable tokens. Check tokenizer or increase suffix length.')
                seen.add(key)
                if first is None:
                    first = ids
                    common = size
                else:
                    common = next((j for j in range(min(common, size)) if ids[j] != first[j]), min(common, size))
                actual = size
                if a.chat:
                    actual = len(tok.apply_chat_template([{'role':'user','content':text}],
                                                         tokenize=True, add_generation_prompt=True))
                if actual + a.target > a.context:
                    p.error('Chat template exceeds context budget')
                low, high = min(low, actual), max(high, actual)
                row = {'prompt':text} if a.format == 'prompt' else {'question':text, 'answer':'none'}
                line = (json.dumps(row, ensure_ascii=False) + '\n').encode()
                out.write(line)
                digest.update(line)
        if a.count > 1 and common != shared:
            p.error('Unexpected common prefix')
        info = dict(source='synthetic', tokenizer=a.tokenizer.name, seed=a.seed, samples=a.count,
                    input_tokens=a.tokens, target_output_tokens=a.target, context=a.context,
                    format=a.format, chat=a.chat, effective_input_range=[low, high],
                    requested_prefix=str(a.prefix), prefix_tokens=shared,
                    measured_shared_tokens=common if a.count > 1 else None,
                    duplicate_rows=0, sha256=digest.hexdigest())
        (stage / 'dataset_info.json').write_text(json.dumps(info, indent=2), encoding='utf8')
        if a.output.exists():
            p.error('Output already exists')
        stage.rename(a.output)
        print(json.dumps(info))


if __name__ == '__main__':
    main()

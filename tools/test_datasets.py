"""Run from repository root after packaging. Requires synthesis dependencies."""
import contextlib
import io
import json
import runpy
import sys
import tempfile
import zipfile
from pathlib import Path
from unittest.mock import patch

import yaml
from tokenizers import Tokenizer, models, pre_tokenizers, decoders, normalizers
from transformers import PreTrainedTokenizerFast


def unpack(name):
    version = yaml.safe_load((Path('07-datasets') / name / 'manifest.yaml').read_text('utf8'))['version']
    with zipfile.ZipFile(f'dist/{name}-{version}.zip') as z:
        z.extractall(root)
    scripts = root / name / 'scripts'
    assert (scripts / 'inspect_jsonl.py').read_bytes() == Path('07-datasets/inspect_jsonl.py').read_bytes().replace(b'\r\n', b'\n')
    return scripts


def invoke(fn, args, reject=False):
    out = io.StringIO()
    with patch.object(sys, 'argv', ['test', *map(str, args)]), contextlib.redirect_stdout(out):
        try:
            fn()
        except SystemExit as exc:
            if reject and exc.code == 2:
                return
            raise
    assert not reject
    return out.getvalue()


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    download = runpy.run_path(str(unpack('dataset-download') / 'download.py'))['main']
    generate = runpy.run_path(str(unpack('dataset-synthesis') / 'generate.py'))['main']
    args = ['math500', '--revision', 'master', '--output', root / 'copy']
    def rejected(fn, args):
        try:
            invoke(fn, args)
        except SystemExit as e:
            return e.code == 2
        return False

    def fetch(**kw):
        assert kw['dataset_id'] == 'HuggingFaceH4/MATH-500'
        (Path(kw['local_dir']) / 'demo.jsonl').write_bytes(b'{}\n')

    invoke(lambda: download(fetch), args)
    invoke(download, args + ['--check-only'])
    (root / 'copy/data/demo.jsonl').write_bytes(b'changed')
    assert rejected(download, args + ['--check-only'])
    vocab = {v: i for i, v in enumerate(sorted(pre_tokenizers.ByteLevel.alphabet()))}
    tok = Tokenizer(models.BPE(vocab, []))
    tok.normalizer = normalizers.NFC()
    tok.pre_tokenizer = pre_tokenizers.ByteLevel(add_prefix_space=False)
    tok.decoder = decoders.ByteLevel()
    local = PreTrainedTokenizerFast(tokenizer_object=tok)
    local.save_pretrained(root / 'tok')
    base = ['--tokens', 128, 256, '--prefix', '0.9', '--count', 4, '--context', 2048,
            '--tokenizer', root / 'tok', '--format', 'gsm8k']
    for dest in ('a', 'b'):
        invoke(generate, base + ['--output', root / dest])
    data = (root / 'a/samples.jsonl').read_bytes()
    assert data == (root / 'b/samples.jsonl').read_bytes()
    rows = [local.encode(json.loads(line)['question']) for line in data.splitlines()]
    assert list(map(len, rows)) == [128, 256, 128, 256]
    assert next(i for i, col in enumerate(zip(*rows)) if len(set(col)) > 1) == 115
    assert rejected(generate, base + ['--context', 256, '--output', root / 'bad'])
    cmd = invoke(generate, ['--tokens', 1024, '--context', 2048, '--count', 4, '--ais-model', 'demo'])
    assert 'synthetic_gen_tokenid' in cmd
    print('Dataset package checks passed')

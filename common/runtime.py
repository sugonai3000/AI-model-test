"""Read-only local inspection and opt-in OpenAI-compatible inference check."""
import argparse
import json
import subprocess
import urllib.parse
import urllib.request
from pathlib import Path

from check_weights import check


def command(*args):
    try:
        p = subprocess.run(args, capture_output=True, text=True, timeout=12)
        return p.stdout.strip() if not p.returncode else {"exit": p.returncode}
    except (OSError, subprocess.TimeoutExpired) as exc:
        return {"error": str(exc)}


def inspect_host(roots, weight):
    result = {
        "interfaces": command("ip", "-br", "addr"),
        "rdma": command("rdma", "link"),
        "devices": command("hy-smi"),
        "listeners": command("ss", "-lnt"),
        "context": command("kubectl", "config", "current-context"),
        "images": command("docker", "image", "ls", "--format", "{{.Repository}}:{{.Tag}} {{.ID}}"),
        "weights": {},
    }
    for root in roots:
        for folder in (root, root / weight):
            if folder.name != weight or not folder.is_dir():
                continue
            try:
                json.loads((folder / "config.json").read_text(encoding="utf8"))
                result["weights"][str(folder)] = check(folder / "model.safetensors.index.json")
            except (OSError, ValueError, KeyError, TypeError) as exc:
                result["weights"][str(folder)] = {"error": str(exc)}
    return result


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def verify(base, model):
    url = urllib.parse.urlsplit(base)
    if url.scheme not in ("http", "https") or not url.hostname or url.username or url.query or url.fragment:
        raise ValueError("Expected service origin without credentials")
    api = base.rstrip("/")
    if not api.endswith("/v1"):
        api += "/v1"
    client = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())

    def request(path, body=None):
        data = json.dumps(body).encode() if body else None
        req = urllib.request.Request(api + path, data, {"Content-Type": "application/json"})
        with client.open(req, timeout=90) as response:
            return json.load(response)

    if model not in {item["id"] for item in request("/models")["data"]}:
        raise ValueError("Unexpected served model")
    reply = request("/chat/completions", dict(model=model, max_tokens=128,
                    messages=[dict(role="user", content="Reply with OK only.")]))
    choice = reply["choices"][0]
    content = choice["message"].get("content")
    if (reply.get("model") != model or choice.get("finish_reason") != "stop"
            or not isinstance(content, str) or not content.strip()):
        raise ValueError("Model mismatch, empty or incomplete response")
    return {"model": model, "chat": "passed", "characters": len(content)}


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="action", required=True)
    probe = sub.add_parser("inspect")
    probe.add_argument("weight")
    probe.add_argument("roots", nargs="*", type=Path)
    smoke = sub.add_parser("verify")
    smoke.add_argument("base")
    smoke.add_argument("model")
    args = parser.parse_args()
    result = (inspect_host(args.roots, args.weight) if args.action == "inspect"
              else verify(args.base, args.model))
    print(json.dumps(result, ensure_ascii=False, indent=2))

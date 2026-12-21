"""Inspect one assigned container without executing commands inside it."""
import argparse
import json
import subprocess

p = argparse.ArgumentParser(description=__doc__)
p.add_argument("runtime", choices=["docker", "k8s"])
p.add_argument("name")
p.add_argument("--image-id", required=True)
p.add_argument("--mount", required=True)
p.add_argument("--context")
p.add_argument("--namespace")
p.add_argument("--container")
a = p.parse_args()

def read(*cmd):
    return json.loads(subprocess.check_output(cmd, timeout=20))

try:
    if a.runtime == "docker":
        obj = read("docker", "container", "inspect", "--", a.name)[0]
        state = obj["State"]
        ready = state["Running"] and not state["Paused"] and not state["Restarting"]
        ready = ready and state.get("Health", {}).get("Status", "healthy") == "healthy"
        image = obj["Image"]
        mounts = [m["Destination"] for m in obj["Mounts"]]
        restarts = obj["RestartCount"]
    else:
        if not all([a.context, a.namespace, a.container]):
            p.error("Specify --context, --namespace and --container")
        obj = read("kubectl", "--context", a.context, "-n", a.namespace,
                   "get", "pod", a.name, "-o", "json")
        status = obj["status"]
        state = next(s for s in status["containerStatuses"] if s["name"] == a.container)
        spec = next(s for s in obj["spec"]["containers"] if s["name"] == a.container)
        ready = (status["phase"] == "Running" and state["ready"] and
                 not obj["metadata"].get("deletionTimestamp") and
                 any(x["type"] == "Ready" and x["status"] == "True" for x in status["conditions"]))
        image = state["imageID"]
        mounts = [m["mountPath"] for m in spec.get("volumeMounts", [])]
        restarts = state["restartCount"]
except (OSError, subprocess.SubprocessError, KeyError, ValueError, TypeError, IndexError, StopIteration) as exc:
    p.exit(2, f"Unavailable: {type(exc).__name__}\n")
print(json.dumps(dict(ready=ready, image=image, mount_found=a.mount in mounts, restarts=restarts)))
if not ready or not image or image != a.image_id or a.mount not in mounts:
    raise SystemExit(1)

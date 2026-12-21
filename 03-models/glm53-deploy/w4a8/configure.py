"""Generate a pinned topology from explicitly assigned Kubernetes Pods."""
import argparse
import json
import sys
from pathlib import Path
import deploy


def build(args):
    c = deploy.load(deploy.HERE / "topology.example.json")
    c.update(context=args.context, namespace=args.namespace, cluster=args.cluster,
             socket_interface=args.interface)
    if args.model_path:
        c["model_path"] = args.model_path
    if args.config_sha256:
        c["model_config_sha256"] = args.config_sha256
    selected = {}
    for role, ranks in c["groups"].items():
        for entry, value in zip(ranks, getattr(args, role)):
            pod, _, container = value.partition(":")
            deploy.need(deploy.NAMES.fullmatch(pod) and pod not in selected,
                        f"Invalid or duplicate pod: {pod}")
            entry.update(pod=pod, container=container)
            selected[pod] = entry
    deploy.need(deploy.NAMES.fullmatch(args.namespace), "invalid namespace")
    data = json.loads(deploy.kube(c, ["get","pod",*selected,"-o","json","--request-timeout=15s"],timeout=25))
    pods = {p["metadata"]["name"]:p for p in data["items"]}
    for pod, entry in selected.items():
        obj = pods[pod]
        names = [s["name"] for s in obj["spec"]["containers"]]
        if not entry["container"] and len(names)==1:
            entry["container"] = names[0]
        deploy.need(entry["container"] in names, f"{pod}: specify pod:container from {names}")
        state = next((s for s in obj["status"].get("containerStatuses",[])
                      if s["name"]==entry["container"]), {})
        deploy.need(state.get("imageID") and state.get("ready"), f"{pod} not ready or missing imageID")
        entry.update(expected_image_id=state["imageID"], expected_node=obj["spec"]["nodeName"])
    return c


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for field in ("context","namespace"):
        parser.add_argument("--"+field, required=True)
    for role,count in deploy.GROUPS.items():
        parser.add_argument("--"+role,required=True,nargs=count,metavar="POD[:CONTAINER]")
    parser.add_argument("--model-path")
    parser.add_argument("--config-sha256")
    parser.add_argument("--interface",default="eno2")
    parser.add_argument("--cluster",default="glm53")
    parser.add_argument("--output",type=Path,default=Path("topology.json"))
    args = parser.parse_args()
    c = build(args)
    with args.output.open("x",encoding="utf8") as f:
        json.dump(c,f,ensure_ascii=False,indent=2)
    try:
        deploy.load(args.output)
        deploy.make_plan(c,deploy.resolve(c))
    except Exception:
        args.output.unlink()
        raise
    print("Topology ready",args.output)


if __name__=="__main__":
    try:
        main()
    except (ValueError,RuntimeError,KeyError,OSError) as e:
        sys.exit(str(e))

"""Check one assigned Linux host via local shell or configured SSH alias."""
import argparse
import subprocess

p = argparse.ArgumentParser(description=__doc__)
p.add_argument("hostname")
p.add_argument("user")
p.add_argument("--ssh", help="existing trusted SSH alias")
p.add_argument("--config")
args = p.parse_args()
if args.config and not args.ssh:
    p.error("--config requires --ssh")
try:
    if args.ssh:
        cmd = ["ssh", "-oBatchMode=yes", "-oStrictHostKeyChecking=yes", "-oConnectTimeout=10"]
        if args.config:
            cmd.extend(["-F", args.config])
        cmd.extend(["--", args.ssh, "hostname && id -un"])
        values = subprocess.check_output(cmd, timeout=20, text=True).strip().splitlines()[-2:]
    else:
        values = [subprocess.check_output([tool], text=True).strip() for tool in ["hostname", "whoami"]]
except (OSError, subprocess.SubprocessError) as exc:
    p.exit(2, f"Identity unavailable: {type(exc).__name__}\n")
if values != [args.hostname, args.user]:
    p.exit(1, "Unexpected host or user. Stop before deployment.\n")
print("OK host and account match")

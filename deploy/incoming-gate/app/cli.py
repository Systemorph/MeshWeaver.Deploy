"""incoming-gate — the operator's commands inside the pod (README.md → *Operator runbook*).

    incoming-gate serve                       run the gate (the entrypoint does this)
    incoming-gate status                      the admin port's /status, read locally
    incoming-gate hold on|off                 the hold switch on the volume (values `hold: true` wins over `off`)
    incoming-gate redeliver --row N | --delivery ID | --state failed|lost
                                              put accepted deliveries back in the queue, due now
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import urllib.request

import gate


def _cfg(path: str | None) -> gate.Config:
    return gate.load_config(path or os.environ.get("GATE_CONFIG", "/etc/incoming-gate/config.json"))


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(prog="incoming-gate", description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--config")
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("serve")
    sub.add_parser("status")
    h = sub.add_parser("hold")
    h.add_argument("switch", choices=["on", "off"])
    r = sub.add_parser("redeliver")
    g = r.add_mutually_exclusive_group(required=True)
    g.add_argument("--row", type=int)
    g.add_argument("--delivery")
    g.add_argument("--state", choices=[gate.FAILED, gate.LOST, gate.DELIVERED])
    a = ap.parse_args(argv)

    if a.cmd == "serve":
        return gate.main(["gate"] + ([a.config] if a.config else []))
    try:
        cfg = _cfg(a.config)
    except (gate.ConfigError, OSError, ValueError) as e:
        print(f"incoming-gate: {e}", file=sys.stderr)
        return 64
    if a.cmd == "status":
        with urllib.request.urlopen(f"http://127.0.0.1:{cfg.admin_port}/status", timeout=10) as resp:
            sys.stdout.write(resp.read().decode())
        return 0
    if a.cmd == "hold":
        if not cfg.hold_file:
            print("incoming-gate: no holdFile configured", file=sys.stderr)
            return 64
        if a.switch == "on":
            with open(cfg.hold_file, "w", encoding="utf-8") as f:
                f.write("held by the operator\n")
        elif os.path.exists(cfg.hold_file):
            os.remove(cfg.hold_file)
        if a.switch == "off" and cfg.hold:
            print("incoming-gate: the hold file is gone, but the values set `hold: true` — the hold stays on until they change")
        print(f"hold file {'present' if os.path.exists(cfg.hold_file) else 'absent'}")
        return 0
    q = gate.Queue(cfg.db_path)
    try:
        n = q.requeue(rid=a.row, delivery_id=a.delivery, state=a.state)
    finally:
        q.close()
    print(json.dumps({"requeued": n}))
    return 0 if n else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

"""Step 0 exit test: run netbench host + client through the coop-anything chaos relay, one run per profile.

    python -I netbench_chaos.py --netbench <netbench.exe> --chaos <coop-anything/tools/chaos/chaos.py> --out <dir>
        [--profiles lan,bad_wifi,mobile_tether,hell] [--reliable 10000] [--latest 1000] [--unreliable 1000] [--rate 10000]

Writes <out>/<profile>-host.json, -client.json, -relay.json (relay stats) and summary.json. Exit code 0 = every run passed.
"""
import argparse
import json
import os
import subprocess
import sys
import time


def free_udp_port():
    import socket

    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def wait_file(path, seconds):
    end = time.time() + seconds
    while time.time() < end:
        if os.path.exists(path) and os.path.getsize(path) > 0:
            try:
                with open(path, encoding="utf-8") as f:
                    return json.load(f)
            except ValueError:
                pass
        time.sleep(0.1)
    raise RuntimeError("relay did not start: " + path)


def parse_json(text):
    try:
        return json.loads(text)
    except ValueError:
        return {"raw": text[-500:]}


def last_json_line(text):
    for line in reversed(text.strip().splitlines()):
        line = line.strip()
        if line.startswith("{"):
            return json.loads(line)
    return {"ok": False, "error": "no output", "raw": text[-500:]}


def run_profile(args, profile):
    host_port = free_udp_port()
    info = os.path.join(args.out, profile + "-relay-info.json")
    if os.path.exists(info):
        os.remove(info)
    load = [str(args.reliable), str(args.latest), str(args.unreliable), str(args.rate)]
    host = subprocess.Popen([args.netbench, "host", str(host_port)] + load, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    relay = subprocess.Popen(
        [sys.executable, "-I", args.chaos, "relay", "--target", "127.0.0.1:%d" % host_port, "--profile", profile,
         "--info-file", info, "--log", os.path.join(args.out, profile + "-packets.jsonl")],
        stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    try:
        relay_info = wait_file(info, 15)
        started = time.time()
        client = subprocess.run([args.netbench, "client", "127.0.0.1", str(relay_info["listen"])] + load,
                                capture_output=True, text=True, timeout=400)
        host_out, _ = host.communicate(timeout=60)
        seconds = time.time() - started
        stats = subprocess.run([sys.executable, "-I", args.chaos, "call", "--rpc-port", str(relay_info["rpc"]), "stats"],
                               capture_output=True, text=True, timeout=15).stdout
    finally:
        for p in (host, relay):
            if p.poll() is None:
                p.kill()
    result = {
        "profile": profile,
        "seconds": round(seconds, 1),
        "host": last_json_line(host_out),
        "client": last_json_line(client.stdout),
        "relay": parse_json(stats),
    }
    result["ok"] = bool(result["host"].get("ok") and result["client"].get("ok"))
    # raw output too: netbench prints its first out-of-order reliable messages there
    with open(os.path.join(args.out, profile + "-host.log"), "w", encoding="utf-8") as f:
        f.write(host_out or "")
    with open(os.path.join(args.out, profile + "-client.log"), "w", encoding="utf-8") as f:
        f.write((client.stdout or "") + (client.stderr or ""))
    for side in ("host", "client", "relay"):
        with open(os.path.join(args.out, "%s-%s.json" % (profile, side)), "w", encoding="utf-8") as f:
            json.dump(result[side], f, indent=1)
    return result


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--netbench", required=True)
    ap.add_argument("--chaos", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--profiles", default="lan,bad_wifi,mobile_tether,hell")
    ap.add_argument("--reliable", type=int, default=10000)
    ap.add_argument("--latest", type=int, default=1000)
    ap.add_argument("--unreliable", type=int, default=1000)
    ap.add_argument("--rate", type=int, default=10000, help="reliable messages per second, each side")
    args = ap.parse_args()
    os.makedirs(args.out, exist_ok=True)
    summary = []
    for profile in args.profiles.split(","):
        r = run_profile(args, profile)
        h, c = r["host"], r["client"]
        print("%-14s %s  %5.1fs  reliable %s/%s order-err %s/%s  latest stale %s/%s last %s/%s  rtt %s/%s ms" % (
            profile, "PASS" if r["ok"] else "FAIL", r["seconds"],
            h.get("reliable", {}).get("got"), c.get("reliable", {}).get("got"),
            h.get("reliable", {}).get("outOfOrder"), c.get("reliable", {}).get("outOfOrder"),
            h.get("latest", {}).get("stale"), c.get("latest", {}).get("stale"),
            h.get("latest", {}).get("last"), c.get("latest", {}).get("last"),
            h.get("rtt"), c.get("rtt")), flush=True)
        summary.append(r)
    with open(os.path.join(args.out, "summary.json"), "w", encoding="utf-8") as f:
        json.dump(summary, f, indent=1)
    return 0 if all(r["ok"] for r in summary) else 1


if __name__ == "__main__":
    sys.exit(main())

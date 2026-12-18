#!/usr/bin/env python3
"""Measure a single installed Sidekick process, no UI or activity controls."""
import argparse
import datetime
import json
import pathlib
import plistlib
import statistics
import subprocess
import time

def sample(pid):
    fields = subprocess.check_output(["ps", "-p", pid, "-o", "rss=,time=,%cpu="], text=True).split()
    rss, cpu, recent = fields
    elapsed = 0.0
    for part in cpu.split(':'):
        elapsed = elapsed * 60 + float(part)
    return time.monotonic(), int(rss) / 1024, elapsed, float(recent)

def measure(seconds, interval):
    pid, = subprocess.check_output(["pgrep", "-x", "Sidekick"], text=True).split()
    info = pathlib.Path.home()/'Library/Input Methods/Sidekick.app/Contents/Info.plist'
    version = plistlib.loads(info.read_bytes())['CFBundleShortVersionString']
    start = datetime.datetime.now().astimezone().isoformat(timespec='seconds')
    first = sample(pid)
    rows = [first]
    for i in range(1, seconds // interval + 1):
        time.sleep(max(0, first[0]+i*interval-time.monotonic()))
        rows.append(sample(pid))
    elapsed = rows[-1][0] - first[0]
    resident = [row[1] for row in rows]
    return dict(version=version, process=pid, started=start, seconds=round(elapsed,2),
                interval=interval, samples=len(rows),
                cpu_percent_one_core=round(100*(rows[-1][2] - first[2])/elapsed,2),
                rss_mib=[round(x,2) for x in [min(resident), statistics.median(resident), max(resident)]],
                note="Main process only. User activity and CPU of helpers are not controlled. GPU unmeasured.")

if __name__ == '__main__':
    p=argparse.ArgumentParser()
    p.add_argument('--seconds', type=int, default=60)
    p.add_argument('--interval', type=int, default=2)
    args = p.parse_args()
    if args.seconds < args.interval or args.interval <= 0:
        p.error("Require seconds >= interval > 0")
    print(json.dumps(measure(args.seconds,args.interval), indent=2))

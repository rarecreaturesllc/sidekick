#!/usr/bin/env python3
"""Aggregate existing Live diagnostic stage times. Never print request or event payloads."""
import argparse
import collections
import datetime
import re
import json
import math
from pathlib import Path

def quantiles(values):
    s=sorted(values)
    return dict(n=len(s), **{key: round(s[math.ceil(q*len(s))-1], 3)
                            for key,q in zip(('p50','p95','p99'),(.5,.95,.99))})

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--since',type=datetime.datetime.fromisoformat,help='ISO 8601, local zone if omitted')
    parser.add_argument('--until',type=datetime.datetime.fromisoformat,help='Exclusive time filter')
    parser.add_argument('--native',action='store_true',help='Only count native Live turns')
    args=parser.parse_args()
    totals = collections.defaultdict(list)
    paths = (Path.home()/'Library/Application Support/Sidekick/Diagnostics').glob('*.json')
    events = [
        ('Finalizing speech','Recognition complete'),
        ('Recognition complete','Live request'),
        ('Live request','Sent to planner'),
        ('Live request','Action executed'),
        ('Recognition complete','Action executed'),
        ('Finalizing speech','Action executed'),
        ('Live request','Live ended'),
    ]
    counts=collections.Counter()
    labels=collections.Counter()
    outcomes=collections.Counter()
    by_label=collections.defaultdict(list)
    for path in paths:
        try:
            d=json.loads(path.read_text())
        except (OSError,ValueError):
            continue
        if d.get('mode')!='Live': continue
        if args.since and d.get('started',0)<args.since.timestamp()*1000: continue
        if args.until and d.get('started',0)>=args.until.timestamp()*1000: continue
        if args.native and not any(e.get('stage')=='Native route' for e in d.get('events',())): continue
        counts["live_records"]+=1
        seen={}
        for e in d.get('events',[]):
            seen.setdefault(e['stage'],e['date'])
        if 'Live request' not in seen: continue
        counts['live_requests']+=1
        kind = 'cold_connect' if 'Planner connected' in seen else 'reuse_or_unknown'
        if 'Action simulated' in seen:
            counts['simulated']+=1
            continue
        if 'Approval requested' in seen:
            counts['prompted']+=1
            continue
        if 'Native route' in seen:
            kind='native'
            counts['native_requests']+=1
            if 'Local model' in seen or 'Sent to planner' in seen:
                counts['native_requests_with_model_event']+=1
            verified=d.get('outcome')=='Native verified'
            if verified:
                counts['verified_requests']+=1
                if 'Live ended' in seen:
                    totals['verified Live request → Live ended'].append(seen['Live ended']-seen['Live request'])
            first_dispatch=True
            for event in d.get('events',[]):
                if event['stage']!='Native result': continue
                match=re.match(r'^([a-zA-Z.]{1,60}) · (verified|dispatched|denied|unsupported|uncertain) · (\d+) ms(?: · stages ([0-9.]+)/([0-9.]+)/([0-9.]+))?',event.get('detail',''))
                if match:
                    label,outcome,total,context,dispatch,verification=match.groups()
                    labels[label]+=1
                    outcomes[outcome]+=1
                    if outcome=='verified':
                        elapsed=float(total)
                        if context is not None:
                            elapsed=sum(map(float,(context,dispatch,verification)))
                            for name,value in [('context',context),('dispatch',dispatch),('verification',verification)]:
                                totals['verified native action · '+name].append(float(value))
                            # Zero dispatch and verification means the target was
                            # already active. Do not count that as issuing input.
                            if float(dispatch)>0 and first_dispatch:
                                first_dispatch=False
                                # The record is timestamped immediately after
                                # completing the action, including trace formatting.
                                first=event['date']-seen['Live request']-float(verification)-float(dispatch)
                                if first>=0 and verified:
                                    totals['verified request → first dispatch (derived)'].append(first)
                        totals['verified native action'].append(elapsed)
                        by_label[label].append(elapsed)
        for a,b in events+([('Live request','Native route'),('Live request','Native result')] if args.native else []):
            if a in seen and b in seen and seen[b]>=seen[a]:
                delta=seen[b]-seen[a]
                totals[f'{a} → {b}'].append(delta)
                if a=='Live request':
                    totals[f'{kind}: {a} → {b}'].append(delta)
    print(json.dumps(dict(counts=counts, native_action_types=labels, native_outcomes=outcomes,
                          verified_action_ms={k:quantiles(v) for k,v in sorted(by_label.items())},
                          ms={k:quantiles(v) for k,v in sorted(totals.items())},
                          note="Historical 24-hour sample may include multiple beta versions and mixed commands. Excludes simulated and prompted turns. 'Action executed' marks first successful client result, not dispatch or verified visible effect."),ensure_ascii=False,indent=2))

if __name__=='__main__': main()

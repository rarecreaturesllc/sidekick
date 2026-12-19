#!/usr/bin/env python3
"""Compare frozen utterances against the released instant matcher and new native router.

Run from the checkout with python3 -B scripts/bench-live.py. No event posting,
network, microphone, screenshots, models, actual apps, user text or diagnostics.
See Tests/LiveBench.md for fixture design, scoring and interpretation.
"""
import argparse
from collections import Counter
import hashlib
import json
import math
from pathlib import Path
import random
import subprocess
import sys
from time import perf_counter_ns as ns

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT/'.build'
BASE_SHA = 'f5ee3c357898d1ee6c794bba692c4a159aa2ee2190fc57679fe716dcb95c59f0'
CORPUS_SHA = 'e6c8d3a9ba7f66d832c732253e3208b34428b935285b1053739d12f455c6a23e'
INPUT = BUILD/'bench-input.json'
OLD = BUILD/'bench-legacy.json'
NEW = BUILD/'bench-native.json'
FIXTURE = 'Open Safari.'
WARM = ['Open Spotify.','Go to the URL bar','Type "Hello World"','Stop','How do I close this window?','Set volume to 30%','Open Safari and go to github.com.']
MEASURE = 8
MODEL_PATHS={'screenPlanner','localAnswer','localPlan'}
NO_MODEL_PATHS={'control','native','contextual','clarification','directPlan','objectiveReview','rejectedPlan'}

def normalize(labels):
    """Resolve equivalent app, key and folder names; never normalize a typed string."""
    out=[]
    for label in labels:
        if label=="wait": label="pause"  # Indefinite waits and pauses share runtime semantics.
        if label.startswith(('app:', 'folder:')):
            kind, value = label.split(':',1)
            value=value.lower()
            if kind=='app':
                value={'chrome':'google chrome','x code':'xcode','apple music':'music',
                       'system preferences':'system settings','text edit':'textedit',
                       'chat gpt':'chatgpt'}.get(value,value)
            label=kind+':'+value
        elif label.startswith('url:'):
            # The trailing slash is optional only when a URL has no path.
            if label.endswith('/') and label.count('/')==3:
                label=label[:-1]
        out.append(label)
    return out

def original_labels(i):
    if not i: return []
    if i.kind=='open':
        if i.text.startswith(('http://','https://')): return ['url:'+i.text]
        if i.text.lower() in {'downloads','desktop','documents','applications','pictures','movies','home'}:
            return ['folder:'+i.text]
        return ['app:'+i.text]
    if i.kind=='type': return ['type:'+i.text]
    if i.kind=='scroll': return ['scrollUp' if (i.dy or i.pages)<0 else 'scrollDown']
    if i.kind=='press':
        k='+'.join(i.keys)
        return [{'cmd+l':'address','cmd+t':'newTab','cmd+f':'findBar','cmd+z':'undo',
                 'cmd+[':'back','cmd+]':'forward','cmd+r':'reload','cmd+=':'zoomIn',
                 'cmd+-':'zoomOut','control+tab':'nextTab','control+shift+tab':'previousTab'
                }.get(k,'press:'+k)]
    return [i.kind]

def legacy():
    started=ns()
    from freefall import instant
    imported=ns()-started
    sha=hashlib.sha256(Path(instant.__file__).read_bytes()).hexdigest()
    if sha != BASE_SHA: raise RuntimeError("This is not the 905197d instant.py reference. Reuse .build/bench-legacy.json or set --python to a 0.2.15 bundled Python.")
    def match(q):
        return instant.match(q,platform='macos',app='Safari')
    started=ns()
    result=match(FIXTURE)
    first=ns()-started
    if not result: raise RuntimeError("Cold fixture missing")
    data=json.loads(INPUT.read_text())
    for q in WARM: match(q)
    rows=[]
    for _ in range(data['passes']):
        for i,q in enumerate(data['texts']):
            start=ns()
            result=match(q)
            duration=ns()-start
            if i>=len(rows):
                rows.append(dict(actions=original_labels(result),kind='actions' if result else 'planner',latency=[]))
            rows[i]['latency'].append(duration)
    OLD.write_text(json.dumps(dict(first=first,import_ns=imported,sha=sha,corpus=data['sha'],rows=rows)))

def quantiles(values):
    s=sorted(values)
    if not s: return None
    return dict(n=len(s), **{key: round(s[math.ceil(q*len(s))-1]/1_000_000,6)
                            for key,q in zip(('p50','p95','p99'),(.5,.95,.99))})

def pct(n,d):
    return round(100*n/d,3) if d else None

def score(cases,raw,name,subset):
    if raw['corpus']!=CORPUS_SHA or len(cases)!=len(raw['rows']):
        raise ValueError('Benchmark input changed')
    counts=Counter()
    entry_paths=Counter()
    transitions={}
    by_group={}
    buckets={}
    misses=[]
    for case,obs in zip(cases,raw['rows']):
        if subset!='all' and subset!=case['split']: continue
        expected=normalize(case['expected'])
        actions=normalize(obs['actions'])
        group=case['group']
        passed=expected==actions
        if not expected: cls='false_positive' if actions else 'deferred'
        elif not actions: cls='false_rejection'
        else: cls='matched' if passed else 'wrong_action'
        counts[cls]+=1
        counts[obs['kind']]+=1
        if 'entry' in obs:
            entry_paths[obs['entry']]+=1
            transitions.setdefault(obs['kind'],Counter())[obs['entry']]+=1
        by_group.setdefault(group,Counter())[cls]+=1
        for bucket in ['all', 'positive' if expected else 'negative', 'routed' if actions else 'deferred', 'group_'+group]:
            buckets.setdefault(bucket,[]).extend(obs['latency'])
        if not passed: misses.append(dict(kind=cls,group=group,expected=expected,observed=actions,text=case['text'][:180]))
    n=sum(counts[k] for k in ('matched','wrong_action','false_rejection','false_positive','deferred'))
    p=sum(counts[k] for k in ('matched','wrong_action','false_rejection'))
    classified=counts['matched']+counts['wrong_action']+counts['false_positive']
    result=dict(name=name,n=n,positive=p,negative=n-p,counts=dict(counts),
        accuracy=pct(counts['matched']+counts['deferred'],n),positive_exact=pct(counts['matched'],p),
        precision=pct(counts['matched'],classified),false_positive_rate=pct(counts['false_positive'],n-p),
        false_rejection_rate=pct(counts['false_rejection'],p),planner_pct=pct(counts['planner'],n),
        cold_first_ms=round(raw['first']/1e6,6),warm_ms={k:quantiles(v) for k,v in buckets.items()},
        by_group={k:dict(v) for k,v in by_group.items()})
    if entry_paths:
        # A clarification can become a local question, and a planner miss can
        # instead become an objective. Record the *first* model boundary only.
        # The benchmark never launches a model or counts subsequent tool turns.
        if sum(entry_paths.values())!=n:
            raise ValueError('Missing Live entry decision')
        if set(entry_paths)-MODEL_PATHS-NO_MODEL_PATHS:
            raise ValueError('Unrecognized Live entry decision')
        model=sum(entry_paths[key] for key in MODEL_PATHS)
        result['live_entry']=dict(paths=dict(entry_paths),from_router={k:dict(v) for k,v in transitions.items()},
            screen_planner_pct=pct(entry_paths['screenPlanner'],n),
            model_path=model,model_path_pct=pct(model,n),no_model_path=n-model,no_model_path_pct=pct(n-model,n),
            scenario='Authorized local Drive, idle session, app audio off. First routing decision only, no models run.')
    if 'lookup' in raw:
        lookup=raw['lookup']
        result['lookup']={k:quantiles(v) if isinstance(v,list) else round(v/1_000_000,6) if k.startswith('first') else v
                          for k,v in lookup.items()}
    if 'import_ns' in raw:
        result['module_import_ms']=round(raw['import_ns']/1e6,6)
    for attr in ('stop','tiered'):
        if attr in raw: result[attr+'_ms']=quantiles(raw[attr])
    (BUILD/f'bench-{name}-{subset}-misses.json').write_text(json.dumps(misses,ensure_ascii=False,indent=2))
    print(name, json.dumps({k:v for k,v in result.items() if k not in ('warm_ms','by_group')}))
    print('warm ms', json.dumps(result['warm_ms']['all']))
    return result

def main():
    p=argparse.ArgumentParser()
    p.add_argument('--legacy-only',action='store_true')
    p.add_argument('--reuse-legacy',action='store_true')
    p.add_argument('--split',default='development',choices=['development','holdout','all'])
    p.add_argument('--python',default=str(BUILD/'Sidekick.app/Contents/Resources/brain/python/bin/python3'))
    p.add_argument('--passes',type=int,default=MEASURE)
    p.add_argument('--strict',action='store_true',help='Fail on any wrong or unintended action in the split')
    p.add_argument('--no-context',action='store_true',help='Omit passive NSWorkspace lookups for fully isolated routing tests')
    args=p.parse_args()
    BUILD.mkdir(exist_ok=True)
    sys.path.insert(0,str(ROOT/'Tests'))
    import LiveBenchCorpus as corpus
    if corpus.digest()!=CORPUS_SHA: raise RuntimeError("The frozen evaluation corpus changed")
    cases=corpus.rows()
    for row in cases:
        row['split']='holdout' if hashlib.sha256(row['text'].encode()).digest()[0]<64 else 'development'
    random.Random(63729).shuffle(cases)
    INPUT.write_text(json.dumps(dict(sha=CORPUS_SHA,texts=[c['text'] for c in cases],passes=args.passes),ensure_ascii=False))
    if not args.reuse_legacy:
        subprocess.run([args.python,'-IB',__file__,'--legacy-worker'],check=True,cwd=ROOT)
    before=json.loads(OLD.read_text())
    if before['sha']!=BASE_SHA or len(before['rows'][0]['latency'])!=args.passes: raise RuntimeError('Mismatched legacy baseline')
    result={'corpus':CORPUS_SHA,'split':args.split,'passes':args.passes,
            'before':score(cases,before,'legacy',args.split)}
    errors=0
    if not args.legacy_only:
        swift=sorted((ROOT/'Sources').glob('LiveGrammar*.swift'))
        swift += [ROOT/'Sources'/f'Live{part}.swift' for part in
                  ('Route','NativeCatalog','Queue','Objective','PlanBuilder','VisualRead')]
        swift += [ROOT/'Tests/LiveBenchNative.swift',ROOT/'Tests/LiveBenchContext.swift']
        exe=BUILD/'bench-native'
        subprocess.run(['swiftc','-O','-whole-module-optimization','-swift-version','5',
                        '-parse-as-library',*map(str,swift),'-o',str(exe)],cwd=ROOT,check=True)
        subprocess.run([str(exe),str(INPUT),str(NEW)]+(['--no-context'] if args.no_context else []),check=True,cwd=ROOT)
        after=json.loads(NEW.read_text())
        result['after']=score(cases,after,'native',args.split)
        paired=Counter()
        for case,old,new in zip(cases,before['rows'],after['rows']):
            if args.split!='all' and args.split!=case['split']: continue
            previous='legacy_miss' if old['kind']=='planner' else 'legacy_match'
            current='model_path' if new['entry'] in MODEL_PATHS else 'no_model_path'
            paired[previous+'_to_'+current]+=1
        result['paired_first_decision']=dict(paired)
        print('paired first decisions',json.dumps(dict(paired)))
        errors=sum(result['after']['counts'].get(c,0) for c in ('false_positive','wrong_action'))
    (BUILD/f'bench-results-{args.split}.json').write_text(json.dumps(result,indent=2))
    if args.strict and errors: sys.exit(f'{errors} potentially unsafe routing predictions')

if __name__=='__main__':
    if sys.argv[1:]==['--legacy-worker']: legacy()
    else: main()

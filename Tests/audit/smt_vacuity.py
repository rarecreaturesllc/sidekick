#!/usr/bin/env python3
"""
Vacuity / triviality analysis for the repository's SMT-LIB models (audit
2026-12-18). For every (check-sat) it re-runs z3 on three derived scripts:

  full      : the file as written up to that check-sat (should equal plain z3 output)
  premises  : every assertion in scope EXCEPT the last one asserted before the
              check-sat (taken to be the negated goal / scenario). If an UNSAT
              check has UNSAT premises, the check is VACUOUS.
  goal-only : only the last assertion, with every other assertion dropped
              (declarations and define-funs kept). If an UNSAT check is still
              UNSAT here, it holds by the definitions alone: no domain
              assumption was needed (a "definitional" / tautological check).

Usage: python3 Tests/audit/smt_vacuity.py [files...]   (default: all repo .smt2)
Requires the z3 binary on PATH.
"""
import glob, os, subprocess, sys


def tokenize(text):
    i, n, out = 0, len(text), []
    while i < n:
        c = text[i]
        if c == ';':
            while i < n and text[i] != '\n':
                i += 1
        elif c in '()':
            out.append(c); i += 1
        elif c.isspace():
            i += 1
        elif c == '|':
            j = text.index('|', i + 1); out.append(text[i:j + 1]); i = j + 1
        elif c == '"':
            j = i + 1
            while text[j] != '"' or text[j + 1:j + 2] == '"':
                j += 2 if text[j] == '"' else 1
            out.append(text[i:j + 1]); i = j + 1
        else:
            j = i
            while j < n and not text[j].isspace() and text[j] not in '();':
                j += 1
            out.append(text[i:j]); i = j
    return out


def commands(text):
    toks, depth, start, cmds = tokenize(text), 0, None, []
    for k, t in enumerate(toks):
        if t == '(':
            if depth == 0:
                start = k
            depth += 1
        elif t == ')':
            depth -= 1
            if depth == 0:
                cmds.append(toks[start:k + 1])
    return [' '.join(c).replace('( ', '(').replace(' )', ')') for c in cmds]


def head(cmd):
    return cmd[1:].split(None, 1)[0].rstrip(')')


def z3(script):
    r = subprocess.run(['z3', '-T:60', '-in', '-smt2'], input=script, capture_output=True, text=True)
    lines = [l for l in r.stdout.split('\n') if l.strip() in ('sat', 'unsat', 'unknown')]
    return lines[-1] if lines else ('ERROR ' + (r.stdout + r.stderr).strip()[:200])


def analyse(path):
    cmds = commands(open(path).read())
    frames = [[]]   # each frame: list of (kind, text) kind in decl/assert/option
    results = []
    idx = 0
    for c in cmds:
        h = head(c)
        if h == 'push':
            frames.append([])
        elif h == 'pop':
            frames.pop()
        elif h == 'reset':
            frames = [[]]
        elif h == 'check-sat':
            idx += 1
            scope = [x for f in frames for x in f]
            asserts = [i for i, (k, _) in enumerate(scope) if k == 'assert']
            def build(keep):
                return '\n'.join(t for i, (k, t) in enumerate(scope) if k != 'assert' or i in keep) + '\n(check-sat)\n'
            full = z3(build(set(asserts)))
            prem = z3(build(set(asserts[:-1]))) if asserts else 'n/a'
            goal = z3(build({asserts[-1]})) if asserts else 'n/a'
            results.append((idx, full, prem, goal, scope[asserts[-1]][1][:110] if asserts else ''))
        elif h in ('get-value', 'get-model', 'exit', 'echo'):
            pass
        elif h == 'assert':
            frames[-1].append(('assert', c))
        else:  # set-logic, set-option, declare-*, define-*
            frames[-1].append(('decl', c))
    return results


def main(argv):
    root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    files = argv or sorted(glob.glob(os.path.join(root, 'Tests', '*.smt2'))) + \
        [os.path.join(root, 'Freefall', 'tests', 'coordinates.smt2')]
    vac = 0
    for f in files:
        print('=== ' + os.path.relpath(f, root))
        for idx, full, prem, goal, last in analyse(f):
            flag = ''
            if full == 'unsat' and prem == 'unsat':
                flag = 'VACUOUS (premises unsat)'; vac += 1
            elif full == 'unsat' and goal == 'unsat':
                flag = 'definitional (goal unsat with no other assertion)'
            elif full == 'unsat':
                flag = 'non-vacuous; uses premises'
            elif full == 'sat':
                flag = 'witness'
            print(f'  #{idx:<2} full={full:<6} premises={prem:<6} goal-only={goal:<6} {flag}')
            print(f'       last assert: {last}')
    print(f'\nvacuous unsat checks: {vac}')
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))

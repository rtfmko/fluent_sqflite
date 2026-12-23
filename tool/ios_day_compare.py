"""Compares two results folders of tool/ios_device_day.sh (a simulator run and a phone run) and prints the markdown tables of
doc/device_performance_ios.md: per step status / tests / seconds, then the probe lines side by side.

  python3 tool/ios_day_compare.py doc/ios_runs/simulator_2026-12-20 <phone results folder>
"""
import os
import re
import sys


def summary(folder):
    rows = {}
    with open(os.path.join(folder, 'summary.tsv'), encoding='utf-8') as f:
        next(f)
        for line in f:
            name, status, passed, skipped, failed, secs = line.rstrip('\n').split('\t')
            rows[name] = (status, int(passed), int(skipped), int(failed), int(secs))
    return rows


def probes(folder):
    """Lines of probes.txt by shape: the numbers are replaced, so the same measurement of two runs gets the same key."""
    out = {}
    seen = {}
    path = os.path.join(folder, 'probes.txt')
    if not os.path.exists(path):
        return out
    for line in open(path, encoding='utf-8', errors='replace'):
        line = line.strip()
        nums = [float(x) for x in re.findall(r'(?<![\w.])-?\d+(?:\.\d+)?', line)]
        if not nums:
            continue
        key = re.sub(r'(?<![\w.])-?\d+(?:\.\d+)?', '#', line)
        n = seen[key] = seen.get(key, 0) + 1
        out[(key, n)] = nums
    return out


def main():
    if len(sys.argv) != 3:
        print('usage: python3 tool/ios_day_compare.py <simulator results folder> <phone results folder>', file=sys.stderr)
        sys.exit(2)
    a, b = summary(sys.argv[1]), summary(sys.argv[2])
    print('| Step | Simulator | iPhone | Time simulator | Time iPhone | Ratio |')
    print('|---|---|---|---|---|---|')
    for name in a:
        sa = a[name]
        sb = b.get(name)
        cell = lambda s: 'pending' if s is None else '%s %d/%d/%d' % (s[0], s[1], s[2], s[3])
        t = lambda s: 'pending' if s is None else '%d s' % s[4]
        ratio = '' if sb is None or sa[4] == 0 else '%.1fx' % (sb[4] / sa[4])
        print('| %s | %s | %s | %s | %s | %s |' % (name, cell(sa), cell(sb), t(sa), t(sb), ratio))
    print('\n(passed/skipped/failed per step)\n')
    pa, pb = probes(sys.argv[1]), probes(sys.argv[2])
    print('| Probe line | Simulator numbers | iPhone numbers | First number: iPhone / simulator |')
    print('|---|---|---|---|')
    for key, va in pa.items():
        vb = pb.get(key)
        label = key[0][:90].replace('|', '/')
        ratio = '' if not vb or not va[0] else '%.1fx' % (vb[0] / va[0])
        print('| %s | %s | %s | %s |' % (label, ' '.join('%g' % x for x in va[:6]), 'pending' if not vb else ' '.join('%g' % x for x in vb[:6]), ratio))


main()

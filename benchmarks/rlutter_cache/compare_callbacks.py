"""Compare the same Shalom workload with C API exports or isolate callbacks."""
import argparse
import json
import os
import subprocess
from pathlib import Path

parser = argparse.ArgumentParser(description=__doc__)
for name in ['matched-vm', 'matched-snapshot', 'stock-vm', 'stock-snapshot', 'library', 'output']:
    parser.add_argument('--' + name, required=True, type=Path)
parser.add_argument('--cpus', default='0-7')
args = parser.parse_args()
arms = [
    ('dl', args.matched_vm, args.matched_snapshot, '--retained'),
    ('callback', args.matched_vm, args.matched_snapshot, '--callbacks'),
    ('stock', args.stock_vm, args.stock_snapshot, '--callbacks'),
]
runs = []
for repeat in range(6):
    for i, size in enumerate([200, 1000, 10000]):
        offset = (repeat + i) % 3
        order = arms[offset:] + arms[:offset]
        if repeat >= 3:
            order.reverse()
        for name, vm, snapshot, flag in order:
            env = dict(os.environ, BENCH_ITEMS=str(size), BENCH_WATCHERS='10', BENCH_SAMPLES='20')
            output = subprocess.check_output(['taskset', '-c', args.cpus, vm, snapshot, args.library, flag], env=env, timeout=120, text=True)
            row, = [json.loads(line) for line in output.splitlines() if line.startswith('{"backend"')]
            assert row['vm_has_json_exports'] == (name != 'stock')
            assert row['backend'] == ('retained' if name == 'dl' else 'callbacks')
            runs.append(dict(arm=name, repeat=repeat+1, **row))
            args.output.write_text(''.join(json.dumps(r, separators=(',', ':')) + '\n' for r in runs))
            print(repeat+1, size, name, row['last_watcher']['median'], flush=True)

"""Run the same observed-cache workload in fresh, alternating processes."""

import argparse
import json
import os
import platform
import subprocess
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--library", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--repeats", type=int, default=3)
    parser.add_argument("--samples", type=int, default=20)
    parser.add_argument("--sizes", default="200,1000,4000,10000")
    parser.add_argument("--watchers", default="10")
    parser.add_argument("--cpu", help="Linux taskset CPU list, e.g. 0-7")
    parser.add_argument("--timeout", type=int, default=300)
    parser.add_argument("--vm", type=Path, help="Patched dartaotruntime executable")
    parser.add_argument("--snapshot", type=Path, required=True, help="Standalone AOT snapshot or Flutter app.so")
    parser.add_argument("--engine", type=Path, help="rlutter host_profile GN output directory")
    parser.add_argument("--assets", type=Path, help="Flutter assets directory")
    args = parser.parse_args()
    if bool(args.vm) == bool(args.engine) or (args.engine and not args.assets):
        parser.error("Pass --vm or the pair --engine and --assets")
    if min(args.repeats, args.samples, args.timeout) < 1:
        parser.error("Repeats, samples and timeout must be positive")
    library = str(args.library.resolve(strict=True))
    snapshot = str(args.snapshot.resolve(strict=True))
    if args.engine:
        engine = args.engine.resolve(strict=True)
        command = [str(engine / "flutter_rust_shell_runner"), str(args.assets.resolve(strict=True)),
                   str(engine / "icudtl.dat"), snapshot]
    else:
        command = [str(args.vm.resolve(strict=True)), snapshot, library]
    if args.cpu:
        command = ["taskset", "-c", args.cpu, *command]
    sizes = [int(size) for size in args.sizes.split(",")]
    watchers = [int(count) for count in args.watchers.split(",")]
    results = {"runtime": "rlutter-profile" if args.engine else "dart-aot",
               "platform": platform.platform(), "cpus": args.cpu, "runs": []}
    for repeat in range(args.repeats):
        for i, size in enumerate(sizes):
            for count in watchers:
                modes = ["frb", "retained"]
                if (repeat + i) % 2:
                    modes.reverse()
                for mode in modes:
                    env = dict(os.environ, SHALOM_LIB=library, SHALOM_BENCH_MODE=mode,
                               BENCH_ITEMS=str(size), BENCH_WATCHERS=str(count),
                               BENCH_SAMPLES=str(args.samples))
                    if args.engine:
                        env.update(FLUTTER_RUST_HEADLESS="1", FLUTTER_RUST_HEADLESS_WIDTH="64",
                                   FLUTTER_RUST_HEADLESS_HEIGHT="64")
                        env.pop("DISPLAY", None)
                        env.pop("WAYLAND_DISPLAY", None)
                    extra = ["--retained"] if args.vm and mode == "retained" else []
                    output = subprocess.run([*command, *extra], env=env, capture_output=True,
                                            text=True, timeout=args.timeout)
                    if output.returncode:
                        raise RuntimeError(output.stdout + output.stderr)
                    row, = [json.loads(line) for line in output.stdout.splitlines()
                            if line.startswith('{"backend"')]
                    if (row["backend"], row["items"], row["watchers"]) != (mode, size, count):
                        raise ValueError(f"Unexpected benchmark output: {row}")
                    results["runs"].append({"repeat": repeat + 1, **row})
                    temp = args.output.with_suffix(".tmp")
                    temp.write_text(json.dumps(results, indent=2) + "\n")
                    temp.replace(args.output)
                    print(f"{mode}: {size} items, {count} watchers, "
                          f"last watcher {row['last_watcher']['median']:.1f} ms", flush=True)


if __name__ == "__main__":
    main()

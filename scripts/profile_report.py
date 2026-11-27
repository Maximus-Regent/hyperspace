"""Summarises a recording of scripts/profile.sh: signposts.ndjson and top.txt in the given folder.

Every mark is one number (see Sources/Hyperspace/Perf.swift). The report gives the count and the spread of
each mark, the dropped frames of the transitions, and the CPU of WindowServer and of the app.
"""
import json
import os
import statistics
import sys
from collections import defaultdict

# The unit of each mark, for the report. Marks that are not listed are plain values.
UNITS = {
    "touch.rejected": "contacts",
    "touch.delivery": "µs", "touch.handle": "µs", "spaces.read": "µs", "render": "µs", "tick.work": "µs",
    "tick.gap": "ms", "tick.frameTime": "ms", "capture": "ms", "capture.failed": "ms", "capture.reused": "ms",
    "present": "ms", "latency.touchToFrame": "ms", "latency.directionToFrame": "ms",
    "phase.releaseToReveal": "ms", "phase.liveCheck": "ms", "phase.reveal": "ms", "gesture.total": "ms",
    "capture.islandWindows": "windows", "spaces.current": "µs", "spaces.membership": "µs",
    "dock.postToConfirmed": "ms", "phase.sampleToReady": "ms", "phase.readyToReveal": "ms", "live.samples": "samples", "live.cacheMatch": "0/1",
    "windowlist.screen": "ms", "windowlist.belowDock": "ms", "windowlist.below": "ms", "windowlist.sample": "ms",
}

ORDER = [
    "touch.delivery", "touch.handle",
    "latency.touchToFrame", "latency.directionToFrame", "capture", "capture.reused", "capture.failed", "present",
    "capture.islandWindows", "render", "tick.work", "tick.gap", "spaces.read", "spaces.current", "spaces.membership",
    "phase.releaseToReveal", "phase.liveCheck", "phase.reveal", "gesture.total",
    "dock.postToConfirmed", "phase.sampleToReady", "phase.readyToReveal", "live.samples", "live.cacheMatch",
    "windowlist.screen", "windowlist.sample", "windowlist.belowDock", "windowlist.below",
]


def percentile(values, p):
    ordered = sorted(values)
    index = min(len(ordered) - 1, max(0, round(p / 100 * (len(ordered) - 1))))
    return ordered[index]


def load_marks(path):
    marks = defaultdict(list)
    times = defaultdict(list)
    with open(path, encoding="utf-8", errors="replace") as handle:
        for line in handle:
            line = line.strip()
            if not line.startswith("{"):
                continue
            try:
                event = json.loads(line)
            except json.JSONDecodeError:
                continue
            name = event.get("signpostName")
            if not name or event.get("eventType") != "signpostEvent":
                continue
            try:
                value = float(event.get("eventMessage", "0"))
            except ValueError:
                continue
            marks[name].append(value)
            times[name].append(event.get("machTimestamp", 0))
    return marks, times


def load_top(path):
    cpu = defaultdict(list)
    if not os.path.exists(path):
        return cpu
    with open(path, encoding="utf-8", errors="replace") as handle:
        for line in handle:
            parts = line.split()
            if len(parts) >= 3 and parts[0].isdigit() and parts[1] in ("WindowServer", "Hyperspace"):
                try:
                    cpu[parts[1]].append(float(parts[2]))
                except ValueError:
                    pass
    # The first sample of `top` has no CPU history.
    return {name: values[1:] or values for name, values in cpu.items()}


def main(folder):
    marks, _ = load_marks(os.path.join(folder, "signposts.ndjson"))
    if not marks:
        print("No marks recorded. Is the installed app a build with Perf.swift in it?")
        return 1

    gestures = len(marks.get("gesture.begin", []))
    keys = len(marks.get("key", []))
    shown = len(marks.get("present", []))
    print(f"Swipes: {gestures} (overlay shown {shown} times), shortcut presses: {keys}, "
          f"Dock switches posted: {len(marks.get('dock.post', []))}")
    print()
    print(f"{'mark':28} {'n':>6} {'p50':>9} {'p90':>9} {'p99':>9} {'max':>9}  unit")
    for name in ORDER + sorted(set(marks) - set(ORDER)):
        values = marks.get(name)
        if not values or name in ("gesture.arm", "gesture.begin", "gesture.release", "key", "dock.post", "tick.frameTime"):
            continue
        unit = UNITS.get(name, "")
        print(f"{name:28} {len(values):6d} {percentile(values, 50):9.2f} {percentile(values, 90):9.2f} "
              f"{percentile(values, 99):9.2f} {max(values):9.2f}  {unit}")

    frame_times = marks.get("tick.frameTime", [])
    gaps = marks.get("tick.gap", [])
    if frame_times and gaps:
        frame = statistics.median(frame_times)
        late = [gap for gap in gaps if gap > frame * 1.5]
        missed = sum(round(gap / frame) - 1 for gap in late)
        print()
        print(f"Display frame time {frame:.2f} ms. Transition frames: {len(gaps)}, late: {len(late)} "
              f"({100 * len(late) / len(gaps):.1f}%), frames missed in total: {missed}")

    reads = len(marks.get("spaces.read", []))
    if gestures + keys:
        print(f"WindowServer Space-list reads: {reads} ({reads / (gestures + keys):.1f} per swipe or press)")

    if gestures + keys and "spaces.current" in marks:
        current = len(marks["spaces.current"])
        print(f"Current-Space reads: {current} ({current / (gestures + keys):.1f} per swipe or press)")
    if "live.cacheMatch" in marks:
        matches = marks["live.cacheMatch"]
        print(f"Destination matched on the first sample: {sum(v == 1 for v in matches)}/{len(matches)} eligible checks")

    cpu = load_top(os.path.join(folder, "top.txt"))
    if cpu:
        print()
        for name, values in sorted(cpu.items()):
            print(f"CPU {name:13} mean {statistics.mean(values):5.1f}%  p90 {percentile(values, 90):5.1f}%  "
                  f"max {max(values):5.1f}%  ({len(values)} one-second samples)")

    summary = {name: {"n": len(v), "p50": percentile(v, 50), "p90": percentile(v, 90), "p99": percentile(v, 99),
                      "max": max(v)} for name, v in marks.items()}
    with open(os.path.join(folder, "summary.json"), "w", encoding="utf-8") as handle:
        json.dump({"marks": summary, "cpu": cpu}, handle, indent=1)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))

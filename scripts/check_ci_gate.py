#!/usr/bin/env python3
"""Check the aggregate gate job waits on every job that gates a merge, and `release` on it."""

import sys
from pathlib import Path
from typing import Final

import yaml

_WORKFLOW: Final[Path] = Path(".github/workflows/ci.yaml")

_GATE: Final[str] = "gate"

_RELEASE: Final[str] = "release"

# `release` publishes rather than gates: it runs on a tag alone, after `gate`.
_NOT_A_GATE: Final[frozenset[str]] = frozenset({_RELEASE})


def main() -> int:
    jobs = yaml.safe_load(_WORKFLOW.read_text(encoding="utf-8"))["jobs"]

    waited_on = frozenset(jobs[_GATE]["needs"])
    should_wait_on: frozenset[str] = frozenset(jobs) - _NOT_A_GATE - {_GATE}

    missing = sorted(should_wait_on - waited_on)
    unexpected = sorted(waited_on - should_wait_on)

    if missing:
        names = ", ".join(missing)
        print(f"{_WORKFLOW}: `{_GATE}` does not wait on {names}", file=sys.stderr)

    if unexpected:
        names = ", ".join(unexpected)
        print(f"{_WORKFLOW}: `{_GATE}` waits on {names}, which gates nothing", file=sys.stderr)

    # `release` reads the conclusion of every job of its run, so a job still running
    #  then would pass unread; waiting on `gate` is what makes them all finished.
    release_unordered: bool = _GATE not in jobs[_RELEASE]["needs"]
    if release_unordered:
        print(f"{_WORKFLOW}: `{_RELEASE}` does not wait on `{_GATE}`", file=sys.stderr)

    return 1 if missing or unexpected or release_unordered else 0


if __name__ == "__main__":
    sys.exit(main())

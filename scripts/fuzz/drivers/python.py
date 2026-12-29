#!/usr/bin/env python3
"""Python runtime driver for scripts/differential_fuzz.rb.

    python3 scripts/fuzz/drivers/python.py INPUTS_JSON [START_INDEX]
    python3 scripts/fuzz/drivers/python.py --version

Reads a JSON array of mutant strings, runs each through the released
package's public API (render(parse_text(source))), and writes one JSON
result per line (flushed): accept (with the canonical text), reject
(ParseError), or crash (any other exception).
"""

import json
import sys

import asciichem
from asciichem import ParseError, parse_text
from asciichem.text import render


def emit(record: dict) -> None:
    sys.stdout.write(json.dumps(record, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def main(argv: list) -> int:
    if argv and argv[0] == "--version":
        print(f"asciichem {asciichem.__version__}")
        return 0
    if not argv:
        sys.stderr.write("usage: python.py INPUTS_JSON [START_INDEX]\n")
        return 2
    with open(argv[0], encoding="utf-8") as handle:
        inputs = json.load(handle)
    start = int(argv[1]) if len(argv) > 1 else 0
    for index in range(start, len(inputs)):
        source = inputs[index]
        try:
            text = render(parse_text(source))
            record = {"index": index, "status": "accept", "text": text}
        except ParseError as error:
            record = {"index": index, "status": "reject", "error": str(error)}
        except Exception as error:  # noqa: BLE001 - non-ParseError is a crash
            record = {
                "index": index,
                "status": "crash",
                "error": f"{type(error).__name__}: {error}",
            }
        emit(record)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

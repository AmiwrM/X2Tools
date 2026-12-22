#!/usr/bin/env python3
"""Compatibility launcher for the original X2Tools download URL."""

import os
import sys


if __name__ == "__main__":
    local_script = os.path.join(os.path.dirname(os.path.abspath(__file__)), "x2tools.sh")
    if os.path.isfile(local_script):
        os.execvp("bash", ["bash", local_script] + sys.argv[1:])

    launcher = """
tmp=$(mktemp) || exit 1
trap 'rm -f -- "$tmp"' EXIT
curl -fsSL 'https://raw.githubusercontent.com/AmiwrM/X2Tools/main/x2tools.sh' -o "$tmp" &&
    bash "$tmp" "$@"
"""
    os.execvp("bash", ["bash", "-c", launcher, "x2tools"] + sys.argv[1:])

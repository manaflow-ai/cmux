#!/usr/bin/env bash
# measurement: run each guard test, print its verdict and failure text
for t in "$@"; do echo "=== $t"; python3 tests/$t.py 2>&1 | grep -vE "^(test_| *ok$|\.+$)" | tail -60; done

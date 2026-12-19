#!/bin/bash
# Recording integrity tests (no audio hardware needed, ~70 s). See docs/TESTING.md.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="$(mktemp -d "${TMPDIR:-/tmp}/am-integrity-XXXXXX")"
swiftc -O -o "$OUT/test" scripts/recording_integrity/main.swift mac/AudioMemo/SegmentedWriter.swift mac/AudioMemo/SegmentMerger.swift
"$OUT/test" "$OUT"
rc=$?
rm -rf "$OUT"
exit $rc

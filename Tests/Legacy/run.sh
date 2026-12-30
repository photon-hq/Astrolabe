#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
base=308062480f438ee9e5e752f3ae078cfe3ef8814d
scratch=$(mktemp -d "${TMPDIR:-/tmp}/astrolabe-legacy.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
git archive "$base" Package.swift Package.resolved Sources Examples Tests | tar -x -C "$scratch"
cp Tests/Legacy/*.swift "$scratch/Tests/AstrolabeTests/"
cp Tests/Legacy/Support/*.swift "$scratch/Tests/AstrolabeTests/Support/"
cp Tests/Legacy/AstrolabeMacrosTests/*.swift "$scratch/Tests/AstrolabeMacrosTests/"
cp Tests/run.sh "$scratch/Tests/"
cd "$scratch"
Tests/run.sh

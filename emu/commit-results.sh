#!/usr/bin/env bash
# Commit out/ back to the emu-check branch under results/latest/.
set +e
git config user.name "emu-trial"
git config user.email "emu-trial@localhost"
rm -rf results/latest
mkdir -p results
cp -r out results/latest
git add results
git commit -m "emu results: run ${GITHUB_RUN_NUMBER:-?} ($(date -u +%Y-%m-%dT%H:%M:%SZ))"
git push origin HEAD:emu-check
echo "results pushed"
exit 0

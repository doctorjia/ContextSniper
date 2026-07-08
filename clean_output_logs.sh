#!/usr/bin/env bash
# Clean all output_logs directories under the repo, preserving conda packages
# and SWE-bench evaluation environments under .cache/.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_ROOT"

echo "Scanning for output_logs directories..."
mapfile -t TARGETS < <(find . -type d -name "output_logs" -not -path "*/.git/*" | sort)

if [ ${#TARGETS[@]} -eq 0 ]; then
    echo "No output_logs directories found."
    exit 0
fi

echo "Found ${#TARGETS[@]} output_logs director(ies):"
TOTAL=0
for d in "${TARGETS[@]}"; do
    SIZE=$(du -sh "$d" | awk '{print $1}')
    echo "  $d  ($SIZE)"
done
echo

echo "=== DRY RUN: nothing will be deleted yet ==="
read -r -p "Proceed with deletion? [y/N] " ans
if [[ ! "$ans" =~ ^[Yy] ]]; then
    echo "Aborted."
    exit 1
fi

for d in "${TARGETS[@]}"; do
    echo "Removing: $d"
    rm -rf -- "$d"
done

echo
echo "Done. Remaining size of scripts/:"
du -sh scripts/ 2>/dev/null || true

#!/usr/bin/env bash
# Validates helm charts affected by staged changes.
# For each changed chart:
#   1. Runs `helm dependency update` if the chart has dependencies
#   2. Runs `helm template` to validate rendering
#
# Environment variables:
#   HELM_HOOK_STRICT=1   Make dependency update failures fatal (default: warn and skip)
#   HELM_HOOK_DEBUG=1    Print verbose output

set -euo pipefail

STRICT="${HELM_HOOK_STRICT:-0}"
DEBUG="${HELM_HOOK_DEBUG:-0}"

debug() {
  [[ "$DEBUG" == "1" ]] && echo "  [debug] $*" >&2 || true
}

# Check prerequisites
if ! command -v helm &>/dev/null; then
  echo "ERROR: helm is not installed or not on PATH" >&2
  exit 1
fi

# Collect unique chart directories from the staged file paths passed by pre-commit.
# Walk up from each file until we find a directory containing Chart.yaml.
declare -A chart_dirs

for file in "$@"; do
  dir="$file"
  while true; do
    dir="$(dirname "$dir")"
    debug "walking: $dir"
    if [[ -f "$dir/Chart.yaml" ]]; then
      chart_dirs["$dir"]=1
      debug "found chart: $dir"
      break
    fi
    # Stop at filesystem/repo root or current directory
    if [[ "$dir" == "." || "$dir" == "/" ]]; then
      debug "no chart found for: $file"
      break
    fi
  done
done

if [[ ${#chart_dirs[@]} -eq 0 ]]; then
  debug "no helm charts affected, nothing to validate"
  exit 0
fi

exit_code=0

# Process charts in sorted order for deterministic output
for chart_dir in $(echo "${!chart_dirs[@]}" | tr ' ' '\n' | sort); do
  chart_name="$(basename "$chart_dir")"
  echo "Validating helm chart: $chart_dir"

  # Check if this chart has dependencies
  if grep -q "^dependencies:" "$chart_dir/Chart.yaml" 2>/dev/null; then
    echo "  Running helm dependency update..."
    if ! dep_output=$(helm dependency update "$chart_dir" 2>&1); then
      echo "  WARNING: helm dependency update failed for $chart_dir" >&2
      echo "$dep_output" | sed 's/^/    /' >&2
      if [[ "$STRICT" == "1" ]]; then
        echo "  FAIL: dependency update failure is fatal (HELM_HOOK_STRICT=1)" >&2
        exit_code=1
      else
        echo "  Skipping helm template for this chart (run with HELM_HOOK_STRICT=1 to fail on this)"
      fi
      continue
    fi
    debug "dependency update succeeded"
  else
    debug "no dependencies in $chart_dir/Chart.yaml, skipping dependency update"
  fi

  echo "  Running helm template..."
  if ! template_output=$(helm template "$chart_name" "$chart_dir" 2>&1); then
    echo "  FAIL: helm template failed for $chart_dir" >&2
    echo "$template_output" | sed 's/^/    /' >&2
    exit_code=1
  else
    echo "  OK"
    debug "template output: $(echo "$template_output" | wc -l) lines"
  fi
done

exit "$exit_code"

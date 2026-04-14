#!/usr/bin/env bash
# Validates helm charts affected by staged changes.
# For each changed chart:
#   1. If the chart has dependencies and Chart.yaml/Chart.lock changed (or charts/
#      directory is empty), runs `helm dependency build` (if Chart.lock exists) or
#      `helm dependency update`. Skips this step entirely when only templates/values
#      changed and deps are already downloaded.
#   2. Runs `helm template` to validate rendering
#
# Charts are validated in parallel (up to N workers where N = CPU core count).
#
# Environment variables:
#   HELM_HOOK_STRICT=1        Make dependency update failures fatal (default: warn and skip)
#   HELM_HOOK_DEBUG=1         Print verbose output (buffered per chart, printed in sorted order)
#   HELM_HOOK_PARALLEL=N      Override max parallel workers (default: auto-detect via nproc/sysctl, fallback 4)
#   HELM_HOOK_SKIP_TESTS=0    Disable --skip-tests on helm template (default: 1, skip test templates)
#   HELM_HOOK_SKIP_REFRESH=0  Disable --skip-refresh on helm dependency update (default: 1, use cached index)

set -euo pipefail

STRICT="${HELM_HOOK_STRICT:-0}"
DEBUG="${HELM_HOOK_DEBUG:-0}"
SKIP_TESTS="${HELM_HOOK_SKIP_TESTS:-1}"
SKIP_REFRESH="${HELM_HOOK_SKIP_REFRESH:-1}"

debug() {
  [[ "$DEBUG" == "1" ]] && echo "  [debug] $*" || true
}

detect_parallelism() {
  # Explicit override takes precedence
  if [[ -n "${HELM_HOOK_PARALLEL:-}" ]] && [[ "${HELM_HOOK_PARALLEL}" =~ ^[0-9]+$ ]] && [[ "$HELM_HOOK_PARALLEL" -gt 0 ]]; then
    echo "$HELM_HOOK_PARALLEL"
    return
  fi
  local cores
  cores=$(nproc 2>/dev/null) \
    || cores=$(sysctl -n hw.ncpu 2>/dev/null) \
    || cores=4
  echo "$cores"
}

# Check prerequisites
if ! command -v helm &>/dev/null; then
  echo "ERROR: helm is not installed or not on PATH" >&2
  exit 1
fi

# Temp dir for per-chart output and exit-code files; cleaned up on exit
tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT INT TERM

# Collect unique chart directories from the staged file paths passed by pre-commit.
# Walk up from each file until we find a directory containing Chart.yaml.
# Also track whether dependency-related files changed per chart, so we can skip
# re-downloading deps when only templates/values changed.
declare -A chart_dirs
declare -A chart_deps_changed

for file in "$@"; do
  dir="$file"
  while true; do
    dir="$(dirname "$dir")"
    debug "walking: $dir"
    if [[ -f "$dir/Chart.yaml" ]]; then
      chart_dirs["$dir"]=1
      # If the changed file is Chart.yaml or Chart.lock, dependencies may have changed
      base="$(basename "$file")"
      if [[ "$base" == "Chart.yaml" || "$base" == "Chart.lock" ]]; then
        chart_deps_changed["$dir"]=1
        debug "dependency file changed: $file"
      fi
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

# ---------------------------------------------------------------------------
# Worker function — runs in a background subshell.
# All output goes to a per-chart temp file; exit code goes to a sidecar file.
# ---------------------------------------------------------------------------
validate_chart() {
  local chart_dir="$1"
  local chart_name
  chart_name="$(basename "$chart_dir")"
  # Build a filesystem-safe key from the chart path
  local safe_key="${chart_dir//\//__}"
  local outfile="$tmpdir/${safe_key}.out"
  local rcfile="$tmpdir/${safe_key}.rc"
  local rc=0

  {
    echo "Validating helm chart: $chart_dir"

    # Dependency handling
    if grep -q "^dependencies:" "$chart_dir/Chart.yaml" 2>/dev/null; then
      # Skip dependency download when Chart.yaml/Chart.lock didn't change and
      # the charts/ directory already has tarballs (deps already present).
      local has_tarballs=0
      compgen -G "$chart_dir/charts/*.tgz" >/dev/null 2>&1 && has_tarballs=1

      if [[ "${chart_deps_changed["$chart_dir"]:-0}" != "1" && "$has_tarballs" == "1" ]]; then
        debug "skipping dependency step: Chart.yaml/Chart.lock unchanged and charts/ already populated"
      else
        local dep_args dep_verb
        if [[ -f "$chart_dir/Chart.lock" ]]; then
          # Chart.lock exists: use 'build' — reads lockfile, no network negotiation
          dep_verb="build"
          dep_args=(helm dependency build "$chart_dir")
          echo "  Running helm dependency build (lockfile present)..."
        else
          # No lockfile: fall back to 'update'
          dep_verb="update"
          dep_args=(helm dependency update)
          [[ "$SKIP_REFRESH" == "1" ]] && dep_args+=(--skip-refresh)
          dep_args+=("$chart_dir")
          echo "  Running helm dependency update..."
        fi

        if ! dep_output=$("${dep_args[@]}" 2>&1); then
          echo "  WARNING: helm dependency $dep_verb failed for $chart_dir"
          echo "$dep_output" | sed 's/^/    /'
          if [[ "$STRICT" == "1" ]]; then
            echo "  FAIL: dependency failure is fatal (HELM_HOOK_STRICT=1)"
            rc=1
          else
            echo "  Skipping helm template for this chart (run with HELM_HOOK_STRICT=1 to fail on this)"
          fi
          echo "$rc" > "$rcfile"
          return "$rc"
        fi
        debug "dependency $dep_verb succeeded"
      fi
    else
      debug "no dependencies in $chart_dir/Chart.yaml, skipping dependency step"
    fi

    # Template rendering
    local template_args=(helm template)
    [[ "$SKIP_TESTS" == "1" ]] && template_args+=(--skip-tests)
    template_args+=("$chart_name" "$chart_dir")

    echo "  Running helm template..."
    if ! template_output=$("${template_args[@]}" 2>&1); then
      echo "  FAIL: helm template failed for $chart_dir"
      echo "$template_output" | sed 's/^/    /'
      rc=1
    else
      echo "  OK"
      debug "template output: $(echo "$template_output" | wc -l) lines"
    fi
  } > "$outfile" 2>&1

  echo "$rc" > "$rcfile"
}

# ---------------------------------------------------------------------------
# Parallel dispatch with a job-slot semaphore
# ---------------------------------------------------------------------------
max_jobs=$(detect_parallelism)
debug "max parallelism: $max_jobs"

# Sort charts for deterministic output ordering later
sorted_charts=()
while IFS= read -r d; do
  sorted_charts+=("$d")
done < <(printf '%s\n' "${!chart_dirs[@]}" | sort)

# Detect bash 4.3+ 'wait -n' support (version check is more reliable than runtime probe)
_has_wait_n=0
if [[ "${BASH_VERSINFO[0]}" -gt 4 ]] || { [[ "${BASH_VERSINFO[0]}" -eq 4 ]] && [[ "${BASH_VERSINFO[1]}" -ge 3 ]]; }; then
  _has_wait_n=1
fi

active_pids=()

for chart_dir in "${sorted_charts[@]}"; do
  # Semaphore: hold at max_jobs concurrent workers
  while [[ "${#active_pids[@]}" -ge "$max_jobs" ]]; do
    if [[ "$_has_wait_n" == "1" ]]; then
      wait -n 2>/dev/null || true
      # Rebuild active_pids by checking which are still running
      still_running=()
      for pid in "${active_pids[@]}"; do
        kill -0 "$pid" 2>/dev/null && still_running+=("$pid") || true
      done
      active_pids=("${still_running[@]}")
    else
      # Fallback: wait for the oldest PID explicitly
      wait "${active_pids[0]}" 2>/dev/null || true
      active_pids=("${active_pids[@]:1}")
    fi
  done

  validate_chart "$chart_dir" &
  active_pids+=("$!")
done

# Wait for all remaining workers (ignore exit codes — we read them from .rc files)
wait || true

# ---------------------------------------------------------------------------
# Collect results in sorted order and compute final exit code
# ---------------------------------------------------------------------------
exit_code=0

for chart_dir in "${sorted_charts[@]}"; do
  safe_key="${chart_dir//\//__}"
  outfile="$tmpdir/${safe_key}.out"
  rcfile="$tmpdir/${safe_key}.rc"

  [[ -f "$outfile" ]] && cat "$outfile"

  if [[ -f "$rcfile" ]]; then
    chart_rc=$(<"$rcfile")
    [[ "$chart_rc" != "0" ]] && exit_code=1
  fi
done

exit "$exit_code"

# pre-commit-hooks

Pre-commit hooks for helm chart validation.

## Hooks

### `helm-template-validate`

Validates changed helm charts by running `helm dependency update` and `helm template`.

Supports monorepo structures — charts can live at any depth in the repository. The hook identifies the affected chart root by walking up from each changed file until it finds a `Chart.yaml`.

**Prerequisites**: `helm` must be installed and on `PATH`.

**Usage** in `.pre-commit-config.yaml`:

```yaml
repos:
  - repo: https://github.com/pujan14/pre-commit-hooks
    rev: v1.0.0
    hooks:
      - id: helm-template-validate
```

**What it does** for each affected chart (charts are validated in parallel):

1. If `Chart.yaml` has a `dependencies:` section and dependency files actually changed:
   - Runs `helm dependency build` when `Chart.lock` exists (uses lockfile, no network round-trip)
   - Falls back to `helm dependency update` when there is no lockfile
   - **Skips entirely** when only templates or values changed and `charts/` already has tarballs (no redundant downloads)
2. Runs `helm template <chart-name> <chart-dir>` to validate rendering

**Configuration** via environment variables:

| Variable | Default | Description |
|---|---|---|
| `HELM_HOOK_STRICT` | `0` | Set to `1` to make dependency update/build failures fatal (useful in CI where all credentials are available) |
| `HELM_HOOK_DEBUG` | `0` | Set to `1` for verbose output (buffered per-chart, printed in sorted order after all charts complete) |
| `HELM_HOOK_PARALLEL` | auto | Max number of charts validated concurrently. Detected via `nproc` (Linux) or `sysctl hw.ncpu` (macOS), falling back to `4`. Set to `1` to disable parallelism. |
| `HELM_HOOK_SKIP_TESTS` | `1` | Pass `--skip-tests` to `helm template`, skipping test templates (`templates/tests/`). Set to `0` to include test templates. |
| `HELM_HOOK_SKIP_REFRESH` | `1` | Pass `--skip-refresh` to `helm dependency update`, skipping the repo index re-download. Set to `0` to always refresh. |

**Performance**: Charts are validated in parallel up to `HELM_HOOK_PARALLEL` workers. Output is buffered and printed in sorted chart-directory order after all workers complete, so output is always deterministic regardless of which chart finishes first. All charts are always validated even if some fail — the hook exits non-zero if any chart fails.

**Handling private registries**: If a chart depends on a private OCI or Helm registry and credentials are unavailable, the dependency step will fail. By default the hook warns and skips template validation for that chart (so the commit is not blocked). In CI, set `HELM_HOOK_STRICT=1` to enforce strict validation.

**Files that trigger the hook**: `Chart.yaml`, `values.yaml`, `values/*.yaml`, `templates/*.yaml`, `templates/*.tpl`

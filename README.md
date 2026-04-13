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

**What it does** for each affected chart:

1. If `Chart.yaml` has a `dependencies:` section, runs `helm dependency update`
2. Runs `helm template <chart-name> <chart-dir>` to validate rendering

**Configuration** via environment variables:

| Variable | Default | Description |
|---|---|---|
| `HELM_HOOK_STRICT` | `0` | Set to `1` to make dependency update failures fatal (useful in CI where all credentials are available) |
| `HELM_HOOK_DEBUG` | `0` | Set to `1` for verbose output |

**Handling private registries**: If a chart depends on a private OCI or Helm registry and credentials are unavailable, `helm dependency update` will fail. By default the hook warns and skips template validation for that chart (so the commit is not blocked). In CI, set `HELM_HOOK_STRICT=1` to enforce strict validation.

**Files that trigger the hook**: `Chart.yaml`, `values.yaml`, `values/*.yaml`, `templates/*.yaml`, `templates/*.tpl`

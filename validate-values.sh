#!/usr/bin/env bash
# validate-values.sh — Validate Helm values files against chart JSON schemas.
#
# Usage: validate-values.sh [helmfile-dir]
#
#   helmfile-dir  Path to the directory containing helmfile.yaml.
#                 Optional: if omitted the script searches for helmfile.yaml
#                 under the current directory (., k8s/, helm/, deploy/).
#
# For each non-local release in helmfile.yaml:
#   1. Pull the chart at the pinned version into .charts/
#   2. Generate values.schema.json if the chart doesn't ship one (helm-schema plugin)
#   3. Patch the schema to forbid unknown keys (additionalProperties: false)
#   4. Rewrite a temporary helmfile that points to the local chart directories
#   5. Run `helmfile lint` for every non-default environment
#
# Dependencies: helm, helmfile, jq, python3 (with PyYAML)
# Helm plugin:  helm plugin install https://github.com/dadav/helm-schema

set -euo pipefail

_TMP_HELMFILE=""
trap 'rm -f "$_TMP_HELMFILE"' EXIT

# Resolved inside main(); declared here so helper functions can reference them
REPO_ROOT=""
HELMFILE_SRC=""
CHARTS_DIR=""

# ── Logging ───────────────────────────────────────────────────────────────────
RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'; BLUE=$'\033[0;34m'; NC=$'\033[0m'
info()  { echo "${GREEN}[INFO]${NC}  $*" >&2; }
warn()  { echo "${YELLOW}[WARN]${NC}  $*" >&2; }
error() { echo "${RED}[ERROR]${NC} $*" >&2; }
step()  { printf '\n%s\n' "${BLUE}━━━━ $* ━━━━${NC}" >&2; }
die()   { error "$*"; exit 1; }

# Post-process helmfile/helm lint output: fix empty JSON pointer path and add colours
colorize_lint_output() {
  local _empty="at ''"
  local _root="at '/' (root level)"
  while IFS= read -r line; do
    line="${line//"$_empty"/"$_root"}"
    line="${line//\[INFO\]/${GREEN}[INFO]${NC}}"
    line="${line//\[ERROR\]/${RED}[ERROR]${NC}}"
    line="${line//\[WARNING\]/${YELLOW}[WARNING]${NC}}"
    printf '%s\n' "$line"
  done
}

# ── Dependency check ──────────────────────────────────────────────────────────
check_deps() {
  local missing=()
  for cmd in helm helmfile jq python3; do
    command -v "$cmd" &>/dev/null || missing+=("$cmd")
  done
  [[ ${#missing[@]} -eq 0 ]] || die "Missing required tools: ${missing[*]}"

  python3 -c "import yaml" 2>/dev/null \
    || die "Python package 'PyYAML' not found — install it with: pip install pyyaml"

  if ! helm plugin list 2>/dev/null | grep -q '^schema'; then
    warn "helm-schema plugin not found — installing from dadav/helm-schema"
    helm plugin install https://github.com/dadav/helm-schema
  fi
}

# ── Parse helmfile (handles multi-doc YAML) ───────────────────────────────────
# Outputs a JSON object:
#   {
#     "environments": ["tst", "data"],          # non-default environments
#     "releases": [
#       { "name": "...", "chart_ref": "...", "version": "...", "is_local": true/false,
#         "chart_name": "...", "repo_url": "...", "oci": true/false }
#     ]
#   }
parse_helmfile() {
  python3 - "$HELMFILE_SRC" <<'EOF'
import sys, yaml, json

with open(sys.argv[1]) as f:
    docs = [d for d in yaml.safe_load_all(f) if d]

repos = {}
environments = []
releases = []

for doc in docs:
    for repo in doc.get("repositories", []):
        repos[repo["name"]] = {"url": repo["url"], "oci": repo.get("oci", False)}

    for env_name in doc.get("environments", {}).keys():
        if env_name != "default":
            environments.append(env_name)

    for r in doc.get("releases", []):
        chart_ref = r.get("chart", "")
        version   = r.get("version", "")
        is_local  = chart_ref.startswith("./") or chart_ref.startswith("/")

        entry = {
            "name":      r["name"],
            "chart_ref": chart_ref,
            "version":   version,
            "is_local":  is_local,
        }

        if not is_local:
            repo_name  = chart_ref.split("/")[0]
            chart_name = chart_ref.split("/")[-1]
            repo       = repos.get(repo_name, {})
            entry.update({
                "chart_name": chart_name,
                "repo_url":   repo.get("url", ""),
                "oci":        repo.get("oci", False),
            })

        releases.append(entry)

print(json.dumps({"environments": environments, "releases": releases}))
EOF
}

# ── Pull a chart from a remote repo ──────────────────────────────────────────
# Prints the local chart directory path on success.
pull_chart() {
  local release_name="$1" chart_ref="$2" version="$3" repo_url="$4" oci="$5"
  local chart_name="${chart_ref##*/}"
  local chart_dir="$CHARTS_DIR/${chart_name}-${version}"

  if [[ -d "$chart_dir" ]]; then
    info "[$release_name] already cached: $chart_dir"
    echo "$chart_dir"
    return 0
  fi

  mkdir -p "$CHARTS_DIR"

  if [[ "$oci" == "True" || "$oci" == "true" ]]; then
    local oci_ref="oci://${repo_url}/${chart_name}"
    info "[$release_name] helm pull $oci_ref --version $version"
    helm pull "$oci_ref" --version "$version" --untar --untardir "$CHARTS_DIR"
  else
    local repo_name="${chart_ref%%/*}"
    info "[$release_name] helm repo add $repo_name $repo_url"
    helm repo add "$repo_name" "$repo_url" --force-update 2>/dev/null || true
    helm repo update "$repo_name" 2>/dev/null || true
    info "[$release_name] helm pull $chart_ref --version $version"
    helm pull "${repo_name}/${chart_name}" --version "$version" --untar --untardir "$CHARTS_DIR"
  fi

  # helm --untar writes to <chart_name>/; rename to include version so we can cache multiple versions
  local default_dir="$CHARTS_DIR/${chart_name}"
  if [[ -d "$default_dir" && ! -d "$chart_dir" ]]; then
    mv "$default_dir" "$chart_dir"
  fi

  [[ -d "$chart_dir" ]] || die "[$release_name] chart directory missing after pull: $chart_dir"
  echo "$chart_dir"
}

# ── Ensure a valid schema exists in the chart directory ──────────────────────
ensure_schema() {
  local release_name="$1" chart_dir="$2"
  local schema="$chart_dir/values.schema.json"

  if [[ -f "$schema" ]]; then
    info "[$release_name] chart ships a schema — patching it"
  else
    info "[$release_name] no schema found — generating from values.yaml"
    (cd "$chart_dir" && helm schema) \
      || die "[$release_name] schema generation failed"
    [[ -f "$schema" ]] || die "[$release_name] helm schema ran but $schema was not created"
    info "[$release_name] schema generated"
  fi

  # Patch schema:
  #   - additionalProperties: false  on all objects that have defined properties (strict)
  #   - additionalProperties: {type: string}  on known free-form map fields (env, annotations…)
  #     and on empty object schemas (no properties defined — inherently a free-form map)
  info "[$release_name] patching schema"
  local tmp; tmp=$(mktemp)
  jq '
    walk(
      if type == "object" and has("properties") then
        .properties |= (
          to_entries | map(
            if (
              # Named free-form map fields common in Helm charts
              (.key | test("^(env|envVars|annotations|podAnnotations|labels|podLabels|commonLabels|nodeSelector|extraEnv|extraLabels|selector|matchLabels)$"))
              or
              # Object with no sub-properties (e.g. "annotations: {}" in values.yaml)
              ((.value | type) == "object" and (.value | has("properties") | not) and (.value.type? == "object"))
            ) then
              .value += {"additionalProperties": {"type": "string"}}
            else .
            end
          ) | from_entries
        )
        | . + {"additionalProperties": false}
      else .
      end
    )
  ' "$schema" > "$tmp" && mv "$tmp" "$schema"
}

# ── Rewrite helmfile to use local chart paths (Python, multi-doc safe) ────────
# Usage: rewrite_helmfile <output_path> [chart_ref=local_path ...]
# The temp helmfile is written into the same directory as the source helmfile so
# that relative values file paths (e.g. values.yaml.gotmpl) still resolve.
rewrite_helmfile() {
  local out_path="$1"; shift
  python3 - "$HELMFILE_SRC" "$out_path" "$@" <<'EOF'
import sys, yaml

helmfile_path = sys.argv[1]
out_path      = sys.argv[2]
replacements  = dict(pair.split("=", 1) for pair in sys.argv[3:])

with open(helmfile_path) as f:
    docs = [d for d in yaml.safe_load_all(f) if d]

for doc in docs:
    for release in doc.get("releases", []):
        ref = release.get("chart", "")
        if ref in replacements:
            release["chart"] = replacements[ref]
            release.pop("version", None)   # local charts don't need a version pin

with open(out_path, "w") as f:
    yaml.dump_all(docs, f, default_flow_style=False, allow_unicode=True)
EOF
}

# ── Main ──────────────────────────────────────────────────────────────────────
main() {
  # ── Resolve helmfile directory ───────────────────────────────────────────────
  # Accepts an optional positional argument: path to the directory containing
  # helmfile.yaml. When omitted, searches common subdirectory names from CWD.
  local helmfile_dir="${1:-}"
  if [[ -n "$helmfile_dir" ]]; then
    REPO_ROOT="$(cd "$helmfile_dir" && pwd)" \
      || die "Directory not found: $helmfile_dir"
  else
    local candidate
    for candidate in . k8s helm deploy infra; do
      if [[ -f "$candidate/helmfile.yaml" ]]; then
        REPO_ROOT="$(cd "$candidate" && pwd)"
        break
      fi
    done
    [[ -n "$REPO_ROOT" ]] \
      || die "helmfile.yaml not found. Pass its parent directory as argument or run from it."
  fi
  [[ -f "$REPO_ROOT/helmfile.yaml" ]] \
    || die "helmfile.yaml not found in: $REPO_ROOT"
  HELMFILE_SRC="$REPO_ROOT/helmfile.yaml"
  CHARTS_DIR="$REPO_ROOT/.charts"

  step "Checking dependencies"
  check_deps

  step "Parsing helmfile"
  local parsed; parsed=$(parse_helmfile)
  info "Environments to lint: $(jq -r '[.environments[]] | join(" ")' <<< "$parsed")"
  info "Releases found: $(jq '.releases | length' <<< "$parsed")"

  step "Pulling remote charts and ensuring schemas"
  local repl_args=()
  local name chart_ref version is_local repo_url oci chart_dir
  while IFS= read -r release; do
    name=$(jq -r '.name'      <<< "$release")
    chart_ref=$(jq -r '.chart_ref' <<< "$release")
    is_local=$(jq -r '.is_local'   <<< "$release")

    if [[ "$is_local" == "true" ]]; then
      warn "[$name] local chart ($chart_ref) — skipping schema validation"
      continue
    fi

    version=$(jq -r '.version'   <<< "$release")
    repo_url=$(jq -r '.repo_url' <<< "$release")
    oci=$(jq -r '.oci'           <<< "$release")

    chart_dir=$(pull_chart "$name" "$chart_ref" "$version" "$repo_url" "$oci")
    ensure_schema "$name" "$chart_dir"
    repl_args+=("${chart_ref}=${chart_dir}")
  done < <(jq -c '.releases[]' <<< "$parsed")

  step "Rewriting helmfile with local chart paths"
  # Temp helmfile lives in the same dir as the original so relative value paths resolve
  _TMP_HELMFILE=$(mktemp "$REPO_ROOT/.helmfile-lint-XXXXXX.yaml")
  local tmp_helmfile="$_TMP_HELMFILE"
  rewrite_helmfile "$tmp_helmfile" "${repl_args[@]+"${repl_args[@]}"}"

  step "Running helmfile lint"
  local lint_failed=false
  local lint_rc lint_output
  local envs_ordered=()
  declare -A env_status
  declare -A env_errors
  while IFS= read -r env; do
    envs_ordered+=("$env")
    echo >&2
    info "Environment: $env"
    lint_rc=0
    lint_output=$(cd "$REPO_ROOT" && helmfile --file "$tmp_helmfile" --environment "$env" lint 2>&1) \
      || lint_rc=$?
    printf '%s\n' "$lint_output" | sed '/^Failed with [0-9]* error/,$d' | colorize_lint_output >&2
    if [[ $lint_rc -eq 0 ]]; then
      info "✓ $env passed"
      env_status["$env"]="passed"
    else
      error "✗ $env failed"
      lint_failed=true
      env_status["$env"]="failed"
      # Extract schema violation lines from the values.yaml errors
      env_errors["$env"]=$(printf '%s\n' "$lint_output" \
        | sed '/^Failed with [0-9]* error/,$d' \
        | grep '^\[ERROR\] values\.yaml:' \
        | sed -e 's/^\[ERROR\] values\.yaml: //' \
              -e "s/at ''/at '\/' (root level)/g")
    fi
  done < <(jq -r '.environments[]' <<< "$parsed")

  step "Summary"
  for env in "${envs_ordered[@]}"; do
    if [[ "${env_status[$env]}" == "passed" ]]; then
      echo "  ${GREEN}✓${NC}  $env" >&2
    else
      echo "  ${RED}✗${NC}  $env" >&2
      while IFS= read -r err; do
        [[ -n "$err" ]] && echo "     ${RED}$err${NC}" >&2
      done <<< "${env_errors[$env]:-}"
    fi
  done

  echo >&2
  if $lint_failed; then
    die "Schema validation failed — fix the errors above and retry."
  fi

  step "All environments passed ✓"
}

main "$@"

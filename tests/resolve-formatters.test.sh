#!/usr/bin/env bash
# Tests for the "Resolve the formatter list" step of autofix.yml.
#
# A reusable workflow checks out the *caller's* repository, so this step's
# logic cannot live in a script file here -- it has to be inline in the YAML.
# To test the code that actually ships, this harness parses autofix.yml,
# pulls that step's `run:` block out, and executes it with a controlled
# environment and working directory. No GitHub, no network.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
workflow="$repo_root/.github/workflows/autofix.yml"
step_name="Resolve the formatter list"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

script="$work/resolve.sh"
python3 - "$workflow" "$step_name" > "$script" <<'PY'
import sys
import yaml

workflow, step_name = sys.argv[1], sys.argv[2]
with open(workflow) as fh:
    doc = yaml.safe_load(fh)

steps = doc["jobs"]["autofix"]["steps"]
matches = [s for s in steps if s.get("name") == step_name]
if len(matches) != 1:
    sys.exit(f"expected exactly one step named {step_name!r}, found {len(matches)}")
run = matches[0].get("run")
if not run:
    sys.exit(f"step {step_name!r} has no `run:` block")
sys.stdout.write(run)
PY
chmod +x "$script"

pass=0
fail=0

# run_case <name> <expected-exit> <expect-stdout-substring|-> <formatters>
#          <cargo-manifests> <ci-workflows> [files-to-create...]
#
# Each case gets a fresh working directory, so "does this file exist" checks
# see only the files the case asks for.
run_case() {
  local name=$1 want_rc=$2 want_out=$3 formatters=$4 manifests=$5 workflows=$6
  shift 6

  local dir
  dir=$(mktemp -d "$work/case.XXXXXX")
  local f
  for f in "$@"; do
    mkdir -p "$dir/$(dirname "$f")"
    : > "$dir/$f"
  done

  local out rc=0
  out=$(
    cd "$dir" &&
      FORMATTERS="$formatters" \
        CARGO_MANIFESTS="$manifests" \
        CI_WORKFLOWS="$workflows" \
        GITHUB_OUTPUT="$dir/github_output" \
        bash "$script" 2>&1
  ) || rc=$?

  local outputs=""
  [ -f "$dir/github_output" ] && outputs=$(cat "$dir/github_output")

  local problem=""
  if [ "$rc" != "$want_rc" ]; then
    problem="exit $rc, wanted $want_rc"
  elif [ "$want_out" != "-" ] && ! printf '%s\n%s\n' "$out" "$outputs" | grep -qF "$want_out"; then
    problem="output did not contain '$want_out'"
  fi

  if [ -z "$problem" ]; then
    printf 'ok   %s\n' "$name"
    pass=$((pass + 1))
  else
    printf 'FAIL %s: %s\n' "$name" "$problem"
    printf '     stdout/stderr: %s\n' "${out//$'\n'/ | }"
    printf '     step outputs: %s\n' "${outputs//$'\n'/ | }"
    fail=$((fail + 1))
  fi
}

# --- The regression this file exists for -----------------------------------
# A repository with no Rust in it, calling with the *default* cargo-manifests
# ("Cargo.toml") and no Cargo.toml on disk. Before the guard this exited 1
# with "cargo-manifests entry 'Cargo.toml' does not exist", which is how
# vishnefske.com ended up having to pass cargo-manifests: "".
run_case 'non-Rust caller, default cargo-manifests, no Cargo.toml' \
  0 'cargo_fmt=false' 'prettier ruff' 'Cargo.toml' '' \
  package.json sign.py

run_case 'non-Rust caller requests its formatters' \
  0 'prettier=true' 'prettier ruff' 'Cargo.toml' '' \
  package.json

run_case 'non-Rust caller, the cargo-manifests:"" workaround still works' \
  0 'cargo_fmt=false' 'prettier' '' '' \
  package.json

run_case 'non-Rust caller, a bogus manifest path is ignored when unused' \
  0 'shfmt=true' 'shfmt' 'does/not/exist/Cargo.toml' '' \
  deploy.sh

# --- cargo-fmt callers are still validated ---------------------------------
run_case 'Rust caller, manifest present' \
  0 'cargo_fmt=true' 'cargo-fmt' 'Cargo.toml' '' \
  Cargo.toml src/main.rs

run_case 'Rust caller, several workspaces present' \
  0 'cargo_fmt=true' 'cargo-fmt shfmt' 'Cargo.toml firmware-rp/Cargo.toml' '' \
  Cargo.toml firmware-rp/Cargo.toml

run_case 'Rust caller, missing manifest is an error' \
  1 "cargo-manifests entry 'firmware-rp/Cargo.toml' does not exist" \
  'cargo-fmt' 'Cargo.toml firmware-rp/Cargo.toml' '' \
  Cargo.toml

run_case 'Rust caller, manifest that is not a Cargo.toml is an error' \
  1 'is not a Cargo.toml' 'cargo-fmt' 'crate/Cargo.lock' '' \
  crate/Cargo.lock

run_case 'Rust caller, shell metacharacters in a manifest path are an error' \
  1 'bad cargo-manifests entry' 'cargo-fmt' 'Cargo.toml;id' '' \
  Cargo.toml

run_case 'Rust caller with empty cargo-manifests is an error, not a silent no-op' \
  1 "'cargo-manifests' is empty" 'cargo-fmt' '' '' \
  Cargo.toml

# --- Input validation that must not have regressed -------------------------
run_case 'empty formatters is an error' \
  1 "input 'formatters' is empty" '' 'Cargo.toml' ''

run_case 'unknown formatter is an error' \
  1 'unknown formatter' 'gofmt' '' ''

run_case 'ci-workflows must be .yml' \
  1 'is not a .yml file' 'prettier' '' 'ci.txt'

run_case 'ci-workflows metacharacters are an error' \
  1 'bad ci-workflows entry' 'prettier' '' 'ci.yml;id'

run_case 'a valid ci-workflows list passes' \
  0 'prettier=true' 'prettier' '' 'ci.yml release.yaml'

# --- Every allowlisted formatter resolves ----------------------------------
run_case 'the whole allowlist is accepted' \
  0 'taplo=true' \
  'cargo-fmt ruff nixfmt nixpkgs-fmt clang-format prettier shfmt taplo' \
  'Cargo.toml' '' \
  Cargo.toml

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]

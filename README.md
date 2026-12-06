# jvishnefske/.github — shared workflows

Reusable GitHub Actions workflows for this account.

## `autofix.yml` — format autofix

A pull request with formatting problems shouldn't need a round trip. This
workflow runs the repo's formatters on the PR head, **amends** the head
commit with the result, force-pushes under a lease, and then dispatches the
CI workflows so the gates re-run on the fixed commit.

The amend keeps the PR history the author's: same author, same message, plus
a `Formatted-by: autofix` trailer. The committer is
`github-actions[bot]`. Nothing else is added — no `Co-Authored-By`, no tool
attribution.

### Caller

```yaml
name: Autofix
on: { pull_request: { types: [opened, synchronize, reopened] } }
permissions: { contents: write, actions: write, pull-requests: read }
concurrency: { group: autofix-${{ github.head_ref }}, cancel-in-progress: true }
jobs:
  autofix:
    uses: jvishnefske/.github/.github/workflows/autofix.yml@v1
    with: { formatters: "cargo-fmt", ci-workflows: "ci.yml" }
```

Pin to a tag (`@v1`) or a commit SHA — not `@main`. This workflow can
rewrite your branches, so you want to know which version is doing it.

### Versioning

`v1` is a **moving major tag**, the usual convention for shared Actions
workflows: it is force-moved to the newest commit that is still
backwards-compatible for callers, so a caller pinned to `@v1` picks up fixes
without editing anything. Breaking changes to the inputs or to the behaviour
get a new major tag (`v2`) and leave `v1` where it is.

If you would rather not be moved under, pin a commit SHA instead.

### Inputs

| Input | Required | Default | Meaning |
| --- | --- | --- | --- |
| `formatters` | yes | — | Space-separated list from the allowlist below. |
| `cargo-manifests` | no | `Cargo.toml` | Space-separated `Cargo.toml` paths, one per workspace. Read and validated **only** when `formatters` includes `cargo-fmt`; repositories with no Rust can leave it alone. |
| `ci-workflows` | no | `""` | Space-separated workflow file names to dispatch after a fix. |
| `toolchain` | no | `stable` | Rust toolchain used for `rustfmt`. |

Because `cargo-manifests` defaults to `Cargo.toml`, it is skipped entirely
unless `cargo-fmt` was asked for — otherwise every non-Rust caller would
fail on a Rust input it never uses. Asking for `cargo-fmt` *with* an empty
`cargo-manifests` is an error rather than a silent no-op.

### Formatter allowlist

Each name maps to a fixed command. Nothing from the inputs is ever executed
as a command; the inputs only select which branch runs, and which paths
`cargo fmt` is pointed at.

| Name | Command | Version |
| --- | --- | --- |
| `cargo-fmt` | `cargo fmt --all --manifest-path <m>` for each `cargo-manifests` entry | `toolchain` input |
| `ruff` | `ruff format .` | pinned `ruff==0.17.6` |
| `nixfmt` | `nixfmt-rfc-style` over tracked `*.nix` | pinned nixpkgs rev |
| `nixpkgs-fmt` | `nixpkgs-fmt` over tracked `*.nix` | pinned nixpkgs rev |
| `clang-format` | `clang-format -i` over tracked C/C++ sources | pinned `clang-format==23.1.5` |
| `prettier` | `npx prettier --write .` | pinned `prettier@3.10.2` |
| `shfmt` | `shfmt -w` over tracked `*.sh`, `*.bash` | pinned `v3.15.0` |
| `taplo` | `taplo fmt` | pinned `0.10.0` |

`ruff` runs `ruff format` only, not `ruff check --fix`: lint fixes can change
behaviour, and this workflow is only allowed to change whitespace.

### Multiple workspaces

Nested crates excluded from the root workspace (embedded firmware with its
own `.cargo/config.toml` and target, say) are invisible to
`cargo fmt --all` at the root. List each one:

```yaml
with:
  formatters: cargo-fmt
  cargo-manifests: >-
    Cargo.toml
    firmware-rp/Cargo.toml
    bootloader-nrf52/Cargo.toml
  ci-workflows: ci.yml
```

### Behaviour, in order

1. **Skip forks.** Runs only for `pull_request` events where the head repo is
   the base repo. A fork's token is read-only, so there is nothing to do.
2. **Loop guard.** If the head commit is already committed by
   `github-actions[bot]` or carries the `Formatted-by: autofix` trailer, exit
   success without touching anything.
3. **Check out the head branch** (not the merge ref) with full history and
   credentials, so the branch can be rewritten.
4. **Run the formatters.** If `git status --porcelain` is empty, exit success:
   already formatted.
5. **Amend.** `git commit --amend` with the original author, message and
   author date preserved, committer `github-actions[bot]`, plus the
   `Formatted-by: autofix` trailer. Then
   `git push --force-with-lease=<branch>:<the SHA the job started from>`.
6. **Lease fallback.** If the lease fails, someone pushed while the job ran.
   Reset to the new head, re-run the formatters there, and add a normal
   commit `style: format (autofix)` with a plain push. If *that* fails, the
   job exits non-zero with the reason.
7. **Re-run the gates.** See below.
8. **Job summary** lists the files that were reformatted.

If the head commit is a merge commit, step 5 adds a commit instead of
amending.

### How the gates get re-run (step 7)

A push made with `GITHUB_TOKEN` does not run workflows. But GitHub still
*creates* the `synchronize` workflow runs it would have started, and parks
them at conclusion `action_required`. Step 7 finds those runs for the new
head SHA and approves them, so they execute as genuine `pull_request` runs.

That detail matters, because **a `workflow_dispatch` run does not satisfy a
required status check.** Measured on `jvishnefske/autofix-sandbox`: after the
amend, `gh workflow run ci.yml --ref <branch>` produced a check run named
`Format` with conclusion `success`, on the PR's head SHA, associated with the
PR — and the merge API still answered

```
Required status check "Format" is expected.
```

with `mergeStateStatus: BLOCKED` and an empty `statusCheckRollup`. Approving
the parked `pull_request` run instead put `Format: SUCCESS` in the rollup and
moved the PR to `CLEAN`.

So approval is the mechanism; `ci-workflows` is only the fallback, used when
the token is not permitted to approve. It is worth setting anyway — a
dispatched run still *shows* the gates passing on the new commit, even if a
required check won't count it.

Approving also re-runs this workflow itself on the amended head, which is why
the loop guard in step 2 exists.

### Requirements on the caller

- `ci-workflows` entries need `workflow_dispatch` in their `on:` (fallback
  path only).
- `permissions: { contents: write, actions: write, pull-requests: read }`.
  A reusable workflow's token cannot exceed the caller's.
- If `main`-style branch protection also applies to PR branches and blocks
  force-pushes by the Actions token, the amend will fail; the job says so.

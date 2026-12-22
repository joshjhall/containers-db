# Repo Baseline — Core Spec

Companion to `SKILL.md`. The language-independent half of the baseline: what
every repo gets whatever it is written in, and the shape the language slices
(`languages/<lang>.md`, contract in `slice-contract.md`) plug into.

Each section ends in **checkable** statements — a file exists, a hook entry is
present, a CI job runs a command — so an audit can test a repo against it
without judgment calls.

---

## 1. Hook layout

The hook runner is **lefthook** (`lefthook.yml` at the repo root). Three stages,
each with a different cost ceiling:

| Stage        | Runs on                        | Budget     | Contents                                              |
| ------------ | ------------------------------ | ---------- | ----------------------------------------------------- |
| `pre-commit` | **staged files only**          | seconds    | formatters (auto-fix + re-stage), fast linters, secret scan, hygiene |
| `commit-msg` | the message file (`{1}`)       | instant    | conform (Conventional Commits)                         |
| `pre-push`   | the pushed range / whole tree  | minutes    | full lint, the single test entry point                |

### Layering: lefthook → just → tool

**Every hook command is a `just` recipe, and the justfile is the only place a
tool's flags appear** (decision #559, applied in #620; background in
[`docs/baseline/hook-layering.md`](../docs/baseline/hook-layering.md)).

```text
lefthook (when + which files)  →  just recipe (how)  →  tool
CI                             →  just recipe (how)  →  tool
```

- **Staged-file scope.** A file-taking recipe is `name *files` under
  `set positional-arguments`. The hook passes `{staged_files}`; with no
  arguments the recipe runs on the whole tree, chosen by exactly **one**
  `git ls-files -z '<pattern>'…` line. Files expand as `"$@"`, so paths with
  spaces survive.
- **Whole-tree list.** Every recipe builds it the same way: `git ls-files -z`
  into a temp file, read back NUL-delimited. Without `-z`, git quotes a
  non-ASCII name into a path that does not exist. The temp file lets a git
  failure fail the recipe, which `< <(git …)` would hide. A tracked file that is
  gone from the working tree is skipped; a dangling symlink is not.
- **Names.** Fixers are `fmt-*` and write in place; checkers are `lint-*` or
  `*-check` and only report. Only a fixer's hook gets `stage_fixed: true`.
- **What stays in the hook.** `glob:`, `exclude:`, `skip:`, and `stage_fixed`.
  A recipe never tests whether its tool is installed — a missing tool fails —
  so CI, which calls recipes directly, has no skip path.
- **`just` is required, never skip-guarded.** Guarding it would silently disable
  every hook at once.
- **Gate.** A hook `run:` segment that does not start with `just `, a guard on
  `just`, a call to an undefined recipe, or a hook `glob:` that disagrees with
  the called recipe's `git ls-files` patterns is a failure
  (`tests/baseline/hook-just-gate.sh` in containers-db, over every render).
- **Cost.** About 17 ms per hook command for the extra `just` process —
  under 100 ms of wall time on a parallel pre-commit stage.

### pre-commit

- Scope every command with `glob:` and pass `{staged_files}` — never the whole
  tree. A pre-commit that lints everything trains people to `--no-verify`.
- `parallel: true` at the stage level.
- **Auto-fixers re-stage their output** with `stage_fixed: true` (formatters:
  shfmt, dprint, taplo, a language formatter). **Linters do not** — a check that
  only reports must not touch the index.
- Exclude vendored and submodule trees (`exclude:`) consistently with the tool's
  own config, so the hook and a whole-tree run agree on the corpus.

### commit-msg

```yaml
commit-msg:
  commands:
    conform:
      skip:
        - run: "! command -v conform >/dev/null 2>&1"
      run: just lint-commit-msg {1}
```

### pre-push

- Runs the **same** test entry point CI runs (§ 6), not a hand-picked subset.
- Re-runs the cheap whole-tree checks that pre-commit only saw a slice of
  (`just fmt-config-check`, `just fmt-toml-check`, `just lint-typos`).
- `glob:` may narrow *when* the suite runs (e.g. only for pushes touching source
  or tests), unless the hook calls a test selector, which must see every push.
  Narrowing *what* it runs is done only by the repo's single selector (§ 6 Test
  tiers), never by a hook-local list.

### The skip-guard rule

An **optional** tool — one a contributor may reasonably not have installed on a
bare host — carries a guard so the hook passes over it instead of blocking the
commit:

```yaml
shellcheck:
  glob: "*.sh"
  skip:
    - run: "! command -v shellcheck >/dev/null 2>&1"
  run: just lint-sh {staged_files}
```

Spell it exactly that way — a `skip:` list whose `run:` exits 0 when the tool is
**absent**. Three classes are **never** guarded:

1. **The build toolchain.** A repo that cannot build without `cargo` (or `go`,
   `swift`, …) does not guard its clippy/rustfmt entries: a contributor without
   the toolchain cannot produce a change worth committing, and a guard there
   only hides a broken environment.
2. **In-repo gates.** A check implemented by a script in the repo that needs only
   what the repo already needs (git, the shell) has no "tool absent" case — its
   absence is a broken checkout, so it must fail.
3. **Merge-conflict detection.** Pure shell; nothing to be absent.

**CI runs every check with no skips.** CI installs each tool (pinned, § 4) and
runs it unguarded; a tool missing in CI is a **failure**, never a skip. The hook
guard exists for contributor machines only. A gate that can be skipped
everywhere is a gate that sits inert unnoticed.

When a gate script itself must express "my tool is absent", it exits a reserved
sentinel (`77`) that the runner renders as `[SKIP] … did not run` — never as
`[ok]`. A silent skip is indistinguishable from a pass.

**Never `--no-verify`.** A hook failure is fixed, not bypassed.

---

## 2. Always-on tools

Every repo gets these regardless of language. A slice adds its language's
tools; it never removes one of these.

| Tool          | Checks                          | Stage(s)               | Config file              | Auto-fix |
| ------------- | ------------------------------- | ---------------------- | ------------------------ | -------- |
| gitleaks      | committed secrets               | pre-commit (`protect --staged`), CI | `.gitleaks.toml` (optional) | no |
| typos         | spelling in code and prose      | pre-push, CI           | `_typos.toml`            | no       |
| dprint        | YAML + JSON formatting          | pre-commit (fix), pre-push (check), CI | `dprint.json` | yes |
| taplo         | TOML formatting                 | pre-commit (fix), pre-push (check), CI | `.taplo.toml` (optional) | yes |
| rumdl         | Markdown lint                   | pre-commit, CI         | `.rumdl.toml`            | no       |
| conform       | Conventional Commits            | commit-msg, CI (PR)    | `.conform.yaml`          | no       |
| actionlint    | GitHub Actions workflows        | pre-commit, CI         | —                        | no       |
| GitLab CI lint | `.gitlab-ci.yml`               | pre-commit, CI         | —                        | no       |

Use actionlint **or** GitLab CI lint according to where the repo's CI runs (a
repo with both runs both).

Hygiene checks, also always on, all at pre-commit:

- **Merge-conflict markers** — reject `^<{7} `, `^>{7} `, `^={7}$` in staged
  files (exclude any file that documents markers on purpose).
- **Trailing whitespace** and **missing EOF newline** — usually covered by the
  formatters for the file types they own; add an explicit check for the rest.
- **Large-file guard** — refuse a staged blob over a fixed size (e.g. 1 MB)
  unless its path is allowlisted.

Pin plugin versions **inside** the config where the tool supports it (dprint
plugins are URLs with a version in the path).

### Editor config

Format-on-save must write what the hooks accept, so the baseline ships editor
settings beside the hooks: `.editorconfig` always, plus `.vscode/settings.json`,
`.vscode/extensions.json` and `.zed/settings.json` for the selected IDEs
(`render.sh --ide vscode,zed`, the default; `--ide none` for neither). Each
slice adds its formatter and linter extensions.

- Editor settings run the **same formatter flags** as the justfile (shfmt's
  `shfmt_flags`, shellcheck's `--severity=warning`). `tests/baseline/editor-config.test.sh`
  reads the flags back from the render and fails on a mismatch.
- They **point at the repo's configs and never repeat their rules**:
  shellcheck and ruff find `.shellcheckrc` and `ruff.toml` themselves, and no
  editor file carries a rule list, a line length, or a disable.
- They are tracked targets, so an edited editor file is drift like any other.

---

## 3. CI shape

Three stages, in order. A later stage depends on the earlier ones; a single
**merge gate** job depends on all of them, so branch protection names one
check rather than a list that drifts.

| Stage      | Runs                                                              |
| ---------- | ----------------------------------------------------------------- |
| `lint`     | every always-on tool + every slice's linters, whole tree, no skips |
| `test`     | the single test entry point (§ 6)                                  |
| `security` | gitleaks over the change's whole range (the PR/MR base to `HEAD`; the **full history** when there is no base — never just the last commit), dependency audit from each slice |

Pinning, on both platforms:

- **Images are pinned to a version tag** (or digest) — never `:latest`, never a
  floating major (`node:22` is a float; `node:22.11.0` is a pin).
- **GitHub Actions pin a full 40-char commit SHA with a `# vX.Y.Z` comment**;
  the SHA and the comment are bumped together (Dependabot's `github-actions`
  ecosystem does this atomically).
- Tool versions come from the repo's single source per tool (§ 4), not from a
  literal in the workflow.

### GitHub Actions

```yaml
permissions:
  contents: read # least privilege; widen per job only where a job needs it

jobs:
  lint:
    runs-on: ubuntu-24.04
    steps:
      - uses: actions/checkout@<40-char-sha> # vX.Y.Z
      - run: bin/install-tools.sh # installs every pinned tool; fails if one is missing
      - run: just lint
  test:
    needs: lint
    runs-on: ubuntu-24.04
    steps:
      - uses: actions/checkout@<40-char-sha> # vX.Y.Z
      - run: bin/install-tools.sh
      - run: just test
  security:
    needs: lint
    runs-on: ubuntu-24.04
    steps:
      - uses: actions/checkout@<40-char-sha> # vX.Y.Z
        with: { fetch-depth: 0 }
      - run: bin/install-tools.sh
      - name: Secret scan (PR range, else full history)
        env:
          BASE_SHA: ${{ github.event.pull_request.base.sha }}
        run: |
          if [ -n "$BASE_SHA" ]; then
            gitleaks detect --redact --log-opts="$BASE_SHA..HEAD"
          else
            gitleaks detect --redact # no PR base: scan everything, never just HEAD~1
          fi
  merge-gate:
    if: always() # a skipped required check counts as PASSED — never let it skip
    needs: [lint, test, security]
    runs-on: ubuntu-24.04
    steps:
      - run: |
          for r in ${{ join(needs.*.result, ' ') }}; do
            [ "$r" = success ] || { echo "a stage did not succeed: $r"; exit 1; }
          done
```

`merge-gate` is the one check branch protection requires. It must run even when
a stage fails, and fail on anything but `success`: with plain `needs:` a failed
stage **skips** the gate, and GitHub treats a skipped required check as passing.

### GitLab CI

```yaml
stages: [lint, test, security]

default:
  image: registry.example.com/dev-tools:1.4.2 # pinned tag, never :latest
  before_script:
    - bin/install-tools.sh

lint:
  stage: lint
  script:
    - just lint

test:
  stage: test
  script:
    - just test

security:
  stage: security
  variables:
    GIT_DEPTH: 0
  script:
    - |
      if [ -n "${CI_MERGE_REQUEST_DIFF_BASE_SHA:-}" ]; then
        gitleaks detect --redact --log-opts="$CI_MERGE_REQUEST_DIFF_BASE_SHA..HEAD"
      else
        gitleaks detect --redact # branch pipeline: no MR base, scan everything
      fi
```

GitLab runs stages in order and fails the pipeline on any failed job, so the
stage list *is* the merge gate; require "Pipelines must succeed" on the project.

`bin/install-tools.sh` and `just lint` / `just test` are placeholders for the
repo's own entry points; `templates/` renders a working set of all three. The
checkable property is that **CI and the hooks call the same entry points**, and
that the install step **fails** when a tool cannot be installed.

### Platform settings

The gate only works if the host enforces it. The required settings are not
files in the repo, so they are specified as data in `platform/` and applied
through the host API (`stibbons setup platform`):

| Setting           | GitHub (`platform/github.yml`)                   | GitLab (`platform/gitlab.yml`)                        |
| ----------------- | ------------------------------------------------ | ----------------------------------------------------- |
| Required gate     | ruleset requires exactly `merge-gate`            | `only_allow_merge_if_pipeline_succeeds`, no skipped pipelines |
| Default branch    | PR required; no force-push or deletion           | protected: no direct push, maintainers merge          |
| Merge             | squash only; delete branch on merge              | squash on by default; remove source branch            |
| Signed commits    | opt-in (`required_signatures`)                   | opt-in (`reject_unsigned_commits`)                    |

`platform/labels.yml` holds the label vocabulary (`type/*`, `severity/*`,
`effort/*`, `status/*`) for both hosts. The platform files a repo does carry
are rendered from `templates/`: Dependabot on GitHub (`github-actions` plus each
slice's ecosystem), Renovate on GitLab (the CI image plus each slice's
ecosystem), `CODEOWNERS`, and issue and PR/MR templates.

---

## 4. Version-pinning policy

**Policy: an exact pin, in one source of truth per tool, read through one
accessor.** Every consumer — the devcontainer post-create, the CI install step,
any gate's fallback runner, the `justfile` — reads the pin through the accessor;
none hardcodes a version.

The reference implementation is librarian's ruff pin: `required-version` at the
top level of `ruff.toml` is the one source, `bin/ruff-version.sh` is the
accessor, and ruff itself **refuses to run** (exit 2) when the binary on PATH
disagrees. That last property is what makes an exact pin self-enforcing: even a
caller with no install step (a bare `ruff` in a hook) cannot run the wrong
version silently.

Where the tool has no built-in version check, the single source is a small
pins file (e.g. `tools.versions`, or `.mise.toml` / `.tool-versions` when the
repo uses mise or asdf) and the accessor is the script that reads it; the CI
install step compares `tool --version` against the pin and fails on mismatch.

### Why exact, not a floor or per-machine installs

- **A floor drifts silently.** `>=0.16` lets a contributor run 0.17 while CI runs
  0.16; a new lint rule fires on one side only and the disagreement surfaces as
  a confusing red build, not as "your tool is the wrong version".
- **Per-machine installs without a pinned source** (whatever `brew`/`apt`
  delivered) are the same drift with no bound at all.
- **An exact pin makes drift loud and local.** The mismatch fails on the
  contributor's machine with the version in the message, before a push.

### What a contributor does when a local tool disagrees

Example: Homebrew upgraded ruff to 0.17 and the repo pins 0.16.10, so ruff exits
2 in the hook.

1. **Install the pinned version, ahead of the system one on PATH** — via a
   per-user tool manager, reading the pin through the accessor:

   ```bash
   uv tool install --force "ruff==$(bin/ruff-version.sh)"   # or:
   pipx install --force "ruff==$(bin/ruff-version.sh)"      # or: mise use ruff@<pin>
   ```

   Ask the tool where it installs rather than assuming a path — the directory is
   configurable and platform-dependent (`uv tool dir --bin`, `pipx environment
   --value PIPX_BIN_DIR`) — and make sure that directory precedes the system
   package manager's prefix on PATH.
2. **Or run the pinned version ephemerally** where the repo's gate supports it
   (`uvx ruff@<pin>`).
3. **Never edit the pin to match your machine.** Bumping a pin is a deliberate
   one-line change in its own commit, followed by the full lint and test run,
   because it changes what every contributor and CI runs.

Bumping: one edit to the single source, then `just lint` + `just test`. A
dependency bot covers only what it has an ecosystem for (GitHub Actions SHAs,
lockfiles, the CI image). The baseline's own tool pins follow § Pin maintenance
below.

### Pin maintenance

A rendered repo's `tools.versions`, `tools.sha256`, and the ruff/uv
`required-version` pins are **refreshed by re-rendering from a newer
containers-db snapshot**, on GitHub and GitLab alike. No bot in the rendered
repo bumps them (#639).

The constraint: `install-tools.sh` verifies every download against
`tools.sha256` and fails on a missing or mismatched entry, so a version and its
per-arch hashes must change in one commit, and the hashes must be ones someone
vetted.

- **Renovate regex managers — rejected.** Hosted Renovate (the Mend app) does
  not run `postUpgradeTasks`, so a `customManagers` entry on `tools.versions`
  could only bump the version. Every such PR would fail the install, in every
  consumer, on every tool release. Dependabot has no ecosystem for these files.
- **A scheduled bump job — rejected.** A job that downloads the newest release
  and writes back the hash it computes is trust-on-first-use. It would accept a
  re-tagged or compromised artifact, which is exactly what `tools.sha256`
  exists to refuse.
- **Re-render — chosen.** The catalog's Tier 2 `pinned_checksum` is the one
  vetted source. containers-db's `bin/baseline-pins.sh` regenerates every pin
  file from it, so version and hashes always arrive together.

To pick up new pins in a rendered repo:

1. Move the pinned containers-db snapshot forward (the `repo-baseline` `rev`
   your renderer builds against, or a newer `stibbons`).
2. Run `stibbons setup standards check`, which reports the pin files as
   `stale`, then `stibbons setup standards init` to rewrite them.
3. Run `just lint` + `just test`, and commit the pin files together.

Do not point a Renovate or Dependabot manager at `tools.versions`,
`tools.sha256`, `ruff.toml`, or `uv.toml`. `tests/baseline/pin-lockstep.test.sh`
fails if a rendered config does, or if any rendered pin disagrees with the
catalog.

---

## 5. Docs minimum

Every repo has:

- **`README.md`** — what the repo is, why it exists, and how to run it (install,
  build, the main commands). A reader with no context can get from clone to a
  working run from the README alone.
- **`CLAUDE.md`**, with **`AGENTS.md`** as a symlink to it (or the reverse) — the
  conventions an AI agent needs that are not derivable from the code: invariants,
  gotchas, what not to touch, how releases work.
- **A "Lint and tests" section** — in the README or CLAUDE.md — listing the
  **exact** commands: the lint entry point, the test entry point, how to install
  the hooks (`lefthook install`), and how to install the pinned tools (§ 4).
  Exact means copy-pasteable, not "run the linters".

The scaffold (`templates/`) writes these as create-only stubs. It writes
`README.md` with the layout and the "Lint and tests" section filled in for the
selected slices, `CLAUDE.md` with its sections to fill in, the `AGENTS.md`
symlink, and `docs/`. After that they belong to the repo: a re-render never
overwrites them, and a drift check never reports them.

---

## 6. Test minimum

- **Logic that decides what gets deleted, kept, or published has tests.**
  Retention and pruning, secret and path guards, release and publish selection,
  anything that removes data or makes something public. These are the paths
  where a silent wrong answer costs the most and is noticed last.
- **One test entry point** — `tests/run.sh` (or `tests/run-all.sh`, or
  `just test` wrapping it) — that the pre-push hook and CI **both** call. Per
  slice test runners are invoked *from* it, not alongside it.
- The entry point **exits non-zero on any failure**, and a caller must read its
  exit code directly: `tests/run.sh | tail` reports `tail`'s status, so a piped
  run exits 0 on a red suite. Capture output to a file instead.
- A gate that cannot run (tool absent) reports itself as **skipped** (§ 1,
  sentinel `77`), never as passed.

### Test tiers

A repo may tier its tests: pre-push runs tests for the diff, the MR/PR gate runs
tests for the affected units and their dependents, the default branch runs the
full suite plus coverage after merge, and scheduled and release runs add the
slow matrices. One selector, shared by every hook and CI job that narrows, picks
the subset and fails toward the full suite. Running the full suite at every tier
also conforms. The tier table and the selector contract are in `test-tiers.md`.

---

## 7. Size budgets

Per-file size budgets have **one** definition:
`review-audit`'s `check-decomposition/thresholds.yml`. This spec does not
restate the numbers — two tables over the same files that must agree is the
duplication that table exists to remove. A language slice may declare an
override (`slice-contract.md` § Size-budget override); the override's value
lives in that same table, not in the slice. The per-language overrides
themselves are defined by the size-budgets work in the repo-baseline epic.

---

## 8. Checklist

What an audit tests, per repo:

- [ ] `lefthook.yml` exists with `pre-commit`, `commit-msg`, and `pre-push` stages
- [ ] pre-commit commands use `glob:` + `{staged_files}`; formatters set `stage_fixed: true`
- [ ] every optional tool has a `skip:` guard; toolchain and in-repo gates have none
- [ ] all always-on tools (§ 2) are present at the listed stages
- [ ] CI has lint → test → security, plus a single merge gate that runs `if: always()` and fails unless every stage succeeded
- [ ] the default branch requires that gate (GitHub: `merge-gate`; GitLab: pipeline must succeed) and refuses force-push
- [ ] on GitHub, Dependabot covers `github-actions` and each slice's package ecosystem
- [ ] on GitLab, Renovate covers the CI image and each slice's package ecosystem
- [ ] the secret scan covers the whole change range, falling back to full history (not `HEAD~1`) when there is no base
- [ ] CI installs every tool and runs every check with no skip guard
- [ ] no CI image uses `:latest` or a floating tag; every action is SHA-pinned with a version comment
- [ ] each tool version has one source of truth and one accessor; no consumer hardcodes it
- [ ] `README.md`, `CLAUDE.md` + `AGENTS.md`, and a "Lint and tests" section with exact commands
- [ ] one test entry point, called by both pre-push and CI
- [ ] if pre-push or the MR/PR gate runs a subset: every hook or job that does calls one selector with one mapping source, which falls back to the full suite on unmapped, deleted, or cross-cutting paths; the full suite can be forced by a label where the MR/PR gate narrows and by an environment variable where pre-push narrows (`test-tiers.md`)
- [ ] delete/keep/publish logic has tests

---

## 9. Status in librarian (as of this spec)

This spec moved from librarian into containers-db (#558); librarian is now a
consumer, and this section records it as one. Librarian is the reference these
rules were drawn from, and it does **not** yet meet all of them. Recorded here
so an audit run against it starts from a known answer rather than a false green:

- **CI does not install or run** dprint, taplo, rumdl, gitleaks, shfmt,
  actionlint, or conform — they run in the hooks only. The § 1 rule "CI runs
  every check with no skips" is therefore not met.
- **Only ruff and typos are pinned** (ruff via `ruff.toml` + `bin/ruff-version.sh`;
  typos as a literal in `ci.yml`, not a single source). The rest come unpinned
  from the devcontainer.
- **CI is not split into lint/test/security stages** — every gate runs inside
  `tests/run-all.sh`, sharded as a matrix, behind a single merge gate.
- **No trailing-whitespace, EOF-newline, or large-file hook.**
- **The test selector misses two fallbacks.** A deleted path that a gate still
  names selects only that gate, and a path matched only by its directory counts
  as mapped; both should select the full suite (`test-tiers.md` § Reference
  implementation). The optional patch-identical rebase skip is not implemented.

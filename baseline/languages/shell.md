# Repo Baseline — Shell Slice

Language slice for shell (bash). Conforms to `../slice-contract.md`; adds to
`../core.md`, never relaxes it. For shell **idioms** — naming, error handling,
bash-3.2 and BSD portability, the fail-loud runtime gate — use the
`shell-scripting` skill; this slice covers only the tooling.

Values are librarian's configuration at the move into containers-db (#558),
which is the reference this slice was drawn from.

## Tools & versions

| Tool       | Purpose                       | Pinned version | Single source / accessor | Class    |
| ---------- | ----------------------------- | -------------- | ------------------------ | -------- |
| shellcheck | static analysis               | unpinned       | — (devcontainer / apt)   | optional |
| shfmt      | formatting (auto-fix)         | unpinned       | — (devcontainer)         | optional |
| bats-core  | test framework                | 1.14.0         | `bin/install-tools.sh`   | optional |
| bash       | runtime; the floor is **3.2** | n/a (floor)    | stock macOS `/bin/bash`  | required |

bash is the runtime, not a lint tool: the floor is 3.2 because that is what
stock macOS ships, and every script must run on it (see `shell-scripting`
§ Portability & Runtime Selection). It is never skip-guarded — there is nothing
to run the scripts without it.

## Config files

`.shellcheckrc` — required.

```ini
# No severity key: .shellcheckrc cannot carry one (shellcheck 0.10.0 silently
# ignores `severity=`), so the floor is --severity=warning on every command line.

shell=bash

# Follow relative `source` lines, so SC1091 needs no global disable.
source-path=SCRIPTDIR
external-sources=true

# per-repo: disable only codes that are wrong for this repo's structure, with
# the reason inline. SC1090: helpers sourced through a runtime-resolved path.
# SC2016: single-quoted `$` that is deliberately not expanded.
disable=SC1090,SC2016
```

The settings lines of this block equal the shipped
`templates/shell/shellcheckrc.tmpl`; `tests/baseline/validate-slices.sh` fails
if they drift apart.

shfmt has no config file here; its flags are fixed in the justfile's
`shfmt_flags` variable (`-i 4 -ci`: 4-space indent, indented `case` arms). The
rendered `.editorconfig` carries the same settings for editors (`[*.sh]
indent_size = 4` / `switch_case_indent = true`), and the VS Code and Zed
settings pass the same flags to shfmt. `tests/baseline/editor-config.test.sh`
fails if any of them drifts from `shfmt_flags`.

## Hook entries

`lefthook.yml` — pre-commit:

```yaml
pre-commit:
  commands:
    shellcheck:
      glob: "*.sh"
      skip:
        - run: "! command -v shellcheck >/dev/null 2>&1"
      run: just lint-sh {staged_files}

    shfmt:
      glob: "*.sh"
      skip:
        - run: "! command -v shfmt >/dev/null 2>&1"
      run: just fmt-sh {staged_files}
      stage_fixed: true
```

Each hook calls a `just` recipe; the flags live only in the justfile
(`core.md` § 1). The slice's recipes: `lint-sh` runs `shellcheck
--severity=warning`, `fmt-sh` runs `shfmt -w -i 4 -ci`, and `fmt-sh-check` runs
`shfmt -d -i 4 -ci` for `just lint`. Each takes the staged files, or every
tracked `*.sh` when called with none.

No separate pre-push entry: the whole-tree shellcheck and portability lint run
inside the single test entry point, which pre-push already calls (`core.md` § 1).

## CI job

These are the **single-slice** jobs. A repo rendered from `templates/` runs the
same tools through `just lint` and `tests/run.sh` inside core's `lint`/`test`
jobs instead (`templates/README.md`).

GitHub Actions — `lint` stage:

```yaml
shell-lint:
  runs-on: ubuntu-24.04
  steps:
    - uses: actions/checkout@<40-char-sha> # vX.Y.Z
    - run: sudo apt-get install -y shellcheck
    - run: command -v shellcheck # fail, never skip, when the install did not land
    - run: bash tests/lint-shellcheck.sh
    - run: bash tests/lint-shell-portability.sh
```

GitLab CI — `lint` stage:

```yaml
shell-lint:
  stage: lint
  image: koalaman/shellcheck-alpine:v0.10.0 # pinned tag, never :latest
  script:
    - apk add --no-cache bash
    - bash tests/lint-shellcheck.sh
    - bash tests/lint-shell-portability.sh
```

`tests/lint-shellcheck.sh` runs `shellcheck --severity=warning` per file over the
shell trees — the same invocation as the hook, so the two agree.
`tests/lint-shell-portability.sh` bans the bash-4 constructs and GNU-only
flags/regex that bash 3.2 and BSD `grep`/`sed`/`env` do not support. Both exit
the `77` sentinel only when their tool is absent; in CI that cannot happen,
because the job installs the tool first.

## Test framework & runner

[bats-core](https://github.com/bats-core/bats-core), with `bats-support` and
`bats-assert` for assertions and `bats-mock` when a test must stub an external
command. Suites are `tests/*.bats`, run as `bats tests/` **from** the single
entry point `tests/run.sh` (`core.md` § 6) — never as a separate CI job, so the
hook, CI, and a developer all run the same thing. On a contributor host without
`bats` the entry point reports the stage as skipped (sentinel `77`), never as
passed. CI is different: its test stage runs `bin/install-tools.sh` first, which
installs the pinned bats and fails if it does not land (`core.md` § 3), so in CI
a missing `bats` is a failure, never a skip (`core.md` § 1). Tests follow
Arrange-Act-Assert (`shell-scripting` § Testing). The reasoning, and the two
properties any shell test framework must keep, are in `shell-scripting`'s
`test-framework.md`.

**Selector.** Test-file selection by text match: a `tests/*.bats` file is
selected when it is the changed path, or when its text names the changed path,
that path's basename, or its owning directory. A suite that walks the tree
always runs. A script that another script sources or runs selects the full
suite, because no text match finds the caller's tests. A suite or script that
builds the changed script's path at run time is missed; the full run after merge
covers that. Shared test plumbing (`tests/run.sh`, helpers the suites load),
`bin/` scripts that the hooks, CI or `tests/run.sh` run, and CI and hook config
are cross-cutting and select the full suite, as do a deleted path and any path
that is not itself a suite and that no suite names by path or basename: a match
on the directory alone adds suites but does not count as coverage
(`test-tiers.md` § The selector contract).
The reference is librarian's `tests/lib/narrow.sh`, except for how it treats
deleted paths, directory-only matches, and scripts that other scripts use
(`test-tiers.md` § Reference implementation). The rendered `tests/run.sh` has no
selector and runs the full suite, which is always allowed. A repo that adds one
must also make `tests/run.sh` pass the selected files to bats **instead of**
`tests/`.

**Legacy exception — librarian itself.** The reference repo predates this
decision and keeps its home-grown harness, `tests/lib/harness.sh`, dispatched
by `tests/run-all.sh`. Migrating its suites would fix no defect. A new repo
does not copy it.

## Size-budget override

`sh` — the `per_language.sh` key under `review_size_thresholds` in
`check-decomposition/thresholds.yml`. Shell carries more lines per unit of
logic than the default budget assumes, so the review lens gives it a looser
pair; the audit lens uses the default.

## Open decisions

- **Pinning shellcheck and shfmt** to an exact version with one source, per
  `core.md` § 4. Both are unpinned today; bats-core is pinned above.

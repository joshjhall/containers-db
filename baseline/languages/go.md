# Repo Baseline — Go Slice

Language slice for Go. Conforms to `../slice-contract.md`; adds to `../core.md`,
never relaxes it. It covers **one module at the repo root**. A repo with a
`go.work`, nested modules or a `vendor/` directory is not covered: `./...` stops
at a nested module, so its code would be neither linted nor tested.

`## Differences from containers` compares the slice with joshjhall/containers'
Go feature at commit `ece35a1a`. No Go templates exist yet, so the `just`
recipes are written out here under `## Hook entries`.

## Tools & versions

| Tool          | Purpose                        | Pinned version | Single source / accessor                                  | Class    |
| ------------- | ------------------------------ | -------------- | --------------------------------------------------------- | -------- |
| go            | compiler, `go vet`, test runner | 1.27.5        | `go.mod` `toolchain` line / `just --evaluate GOTOOLCHAIN` | required |
| gofmt         | format (auto-fix)              | 1.27.5         | `go.mod` `toolchain` line (ships with the toolchain)      | required |
| oldest Go     | oldest Go the code supports    | 1.27.0 (floor) | `go.mod` `go` line / `go list -m -f '{{.GoVersion}}'`     | required |
| golangci-lint | lint                           | 2.16.0         | `justfile` / `just --evaluate golangci_lint_version`      | optional |
| govulncheck   | known vulnerabilities          | 1.11.0         | `justfile` / `just --evaluate govulncheck_version`        | optional |

`go` and `gofmt` are the build toolchain, so their hooks are **never**
skip-guarded (`core.md` § 1). golangci-lint and govulncheck are **optional**:
their hooks are guarded, and CI runs them unguarded.

**The `toolchain` line alone is not an exact pin.** Go reads it as a minimum: a
newer local Go runs instead. The justfile therefore exports the line's value as
`GOTOOLCHAIN`, and then exactly that version runs, downloaded by the `go`
command if needed. This needs a local Go of 1.21 or newer. A bare `go build`
outside `just` still follows the minimum rule.

**No goimports.** A missing or unused import already fails the build, editors
fix imports on save, and goimports would be one more tool to pin.

**Why not an older 1.27.** On 1.27.2 and 1.27.4, `govulncheck` fails a program
that uses `net/http`, because the standard library itself has a known
vulnerability there.

## Config files

`go.mod` — required: these lines.

```text
// per-repo: the module path.
module example.com/project

// per-repo: the oldest Go the code supports.
go 1.27.0

// The exact Go every recipe runs; the justfile exports it as GOTOOLCHAIN.
toolchain go1.27.5
```

Write the `go` line with all three numbers. `go mod tidy` drops the `toolchain`
line when both name the same version, and the justfile then uses the `go` line;
`go 1.27` names no release, so every recipe that runs Go would fail.

`go.sum` — required once the module has a dependency, and committed. The `go`
command fails, rather than editing either file, when `go.mod` or `go.sum` is out
of date.

`.golangci.yml` — required.

```yaml
# Schema v2. A misspelled top-level key is ignored without a warning, so run
# `golangci-lint config verify` after an edit.
version: "2"

run:
  # Wait for another golangci-lint on this machine instead of failing.
  allow-serial-runners: true

linters:
  # errcheck, govet, ineffassign, staticcheck, unused.
  default: standard
  enable:
    - errorlint
    - gocritic
    - gosec
    - nakedret
    - nolintlint
    - revive
    - unparam
  settings:
    gosec:
      config:
        global:
          # Ignore gosec's own `#nosec` comments, which need no reason.
          nosec: true
    nolintlint:
      require-explanation: true
      require-specific: true
  exclusions:
    presets:
      - comments
      - common-false-positives
      - legacy
      - std-error-handling
    rules:
      - path: _test\.go
        linters:
          - gosec

issues:
  # Report every problem; the defaults stop at 50 per linter and 3 alike.
  max-issues-per-linter: 0
  max-same-issues: 0
```

- **The presets** drop reports most repos would silence by hand, such as an
  unchecked `defer f.Close()` or a missing doc comment. They also hide some
  security and correctness rules:
  - `common-false-positives` hides gosec's G103 (`unsafe`), G204 (a command built
    from a variable) and G304 (a file path from a variable). gosec still reports
    a command or path as G702 or G703 when it can trace it to a source it knows,
    such as an HTTP request.
  - `legacy` hides gosec's G301, G302 and G307 (file and directory permissions)
    and G104 (which repeats errcheck), staticcheck's SA4011 (a `break` with no
    effect), and `go vet`'s "possible misuse of unsafe.Pointer".

  Remove both presets in a repo that uses `unsafe`, runs commands with elevated
  rights, writes secrets to disk, or takes commands or paths from another
  untrusted source, such as a message queue.
- **`nolintlint`** makes every `//nolint` name its linter and give a reason. It
  does not check gosec's `#nosec`, so the config turns that comment off.
- **The other linters added to the standard set:** `errorlint` finds wrapped
  errors compared with `==`, `gocritic` finds suspicious code such as duplicate
  branches, `gosec` finds security problems, `nakedret` finds bare returns in long
  functions, `revive` replaces the removed `golint`, and `unparam` finds
  parameters that are never used or always get the same value.
- **No formatter is enabled here.** The `gofmt` hook is the only formatter.

`tests/run.sh` — required: the single entry point (`core.md` § 6).

```bash
#!/usr/bin/env bash
# Single test entry point: the pre-push hook and CI both call this.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

# Arguments replace ./..., so a flag needs its packages after it.
[ "$#" -gt 0 ] || set -- ./...
go test "$@"
```

This is the single-slice runner. It has no `77` skip: go is required, so a
missing go is a failure. In a repo with several slices, the `go test` line
becomes one stage of the composed runner. Run it through `just test`, which
exports the pinned `GOTOOLCHAIN`.

`.github/dependabot.yml` — required on GitHub: this entry, added to core's
`updates:` list (`core.md` § 8). Dependabot updates only what the file lists.

```yaml
- package-ecosystem: gomod
  directory: /
  schedule:
    interval: weekly
  groups:
    gomod:
      patterns:
        - "*"
```

This covers the modules in `go.mod`, not its `toolchain` line or the two versions
in the justfile. Bump those by hand, the `toolchain` line at least for every Go
security release.

On GitLab, core's `renovate.json` needs no addition: Renovate finds the modules, the
`toolchain` line and the image tags in `.gitlab-ci.yml` by itself. It updates the
`toolchain` line and the image tags in separate merge requests, so merge the two
together. The versions in the justfile are still bumped by hand.

## Hook entries

`lefthook.yml` — pre-commit:

```yaml
pre-commit:
  commands:
    gofmt:
      glob: "*.go"
      run: just fmt-go {staged_files}
      stage_fixed: true

    golangci-lint:
      glob:
        - "*.go"
        - "go.mod"
        - "go.sum"
        - ".golangci.yml"
      skip:
        - run: "! command -v golangci-lint >/dev/null 2>&1"
      run: just lint-go
```

`lefthook.yml` — pre-push:

```yaml
pre-push:
  commands:
    gofmt:
      glob:
        - "*.go"
        - "go.mod"
      run: just fmt-go-check

    golangci-lint:
      glob:
        - "*.go"
        - "go.mod"
        - "go.sum"
        - ".golangci.yml"
      skip:
        - run: "! command -v golangci-lint >/dev/null 2>&1"
      run: just lint-go

    govulncheck:
      glob:
        - "*.go"
        - "go.mod"
        - "go.sum"
      skip:
        - run: "! command -v govulncheck >/dev/null 2>&1"
      run: just audit-go

    tests:
      glob: "*"
      run: just test
```

`justfile` — the slice's recipes, added to core's justfile (which sets
`positional-arguments` and defines `test` as `bash tests/run.sh`):

```just
# The exact Go to run: go.mod's toolchain line, or its go line without one.
export GOTOOLCHAIN := `awk '$1 == "go" && v == "" { v = "go" $2 } $1 == "toolchain" { v = $2 } END { print v }' go.mod`

golangci_lint_version := "2.16.0"
govulncheck_version := "1.11.0"

# Format Go in place. No arguments: every tracked *.go.
fmt-go *files:
    #!/usr/bin/env bash
    set -euo pipefail
    if [ "$#" -eq 0 ]; then
        list="$(mktemp)"
        trap 'rm -f "$list"' EXIT
        git ls-files -z '*.go' >"$list"
        while IFS= read -r -d '' f; do if [ -e "$f" ] || [ -L "$f" ]; then set -- "$@" "$f"; fi; done <"$list"
    fi
    # The gofmt on PATH may be another version: GOTOOLCHAIN switches only `go`.
    goroot="$(go env GOROOT)"
    [ "$#" -eq 0 ] || "$goroot/bin/gofmt" -s -w -- "$@"

# Check the formatting of every tracked *.go without writing. It takes no file
# list, so its hook can also run when only the Go version changes.
fmt-go-check:
    #!/usr/bin/env bash
    set -euo pipefail
    list="$(mktemp)"
    trap 'rm -f "$list"' EXIT
    git ls-files -z '*.go' >"$list"
    while IFS= read -r -d '' f; do if [ -e "$f" ] || [ -L "$f" ]; then set -- "$@" "$f"; fi; done <"$list"
    goroot="$(go env GOROOT)"
    # -d exits 1 on a difference; -l would exit 0.
    [ "$#" -eq 0 ] || "$goroot/bin/gofmt" -s -d -- "$@"

# Lint the whole module, tests included. Fails on any version but the pin.
lint-go:
    #!/usr/bin/env bash
    set -euo pipefail
    have="$(golangci-lint version --short)"
    if [ "${have#v}" != "{{ golangci_lint_version }}" ]; then
        echo "ERROR: golangci-lint is $have, the pin is {{ golangci_lint_version }}: run 'just install-golangci-lint'" >&2
        exit 1
    fi
    golangci-lint run ./...

# Report known vulnerabilities in code the module can reach.
audit-go:
    govulncheck ./...

# Install both optional tools. A CI job installs only the one it uses.
install-go-tools: install-golangci-lint install-govulncheck

# Install the pinned golangci-lint where core's tools go.
install-golangci-lint:
    GOBIN="${TOOLS_BIN:-$HOME/.local/bin}" go install "github.com/golangci/golangci-lint/v2/cmd/golangci-lint@v{{ golangci_lint_version }}"

# Install the pinned govulncheck where core's tools go.
install-govulncheck:
    GOBIN="${TOOLS_BIN:-$HOME/.local/bin}" go install "golang.org/x/vuln/cmd/govulncheck@v{{ govulncheck_version }}"
```

Core's `lint` recipe also runs `just lint-go` and `just fmt-go-check`.

- **golangci-lint lints the whole module, even at pre-commit.** This is the one
  exception to `core.md`'s staged-files rule: it type-checks packages, not single
  files. Its cache keeps the repeat runs short. Its recipe takes no file list, so
  its glob only decides when it runs.
- **`just` needs `go.mod`.** The `GOTOOLCHAIN` line is evaluated for every
  recipe, so without a `go.mod` all of them fail, core's included.
- **gofmt checks `testdata/` too.** `./...` skips it, but `git ls-files` does
  not. Give a fixture that must stay badly formatted or invalid another
  extension, such as `.go.txt`.
- **`go install` rather than a release binary.** golangci-lint's own
  documentation recommends its binaries. Installed this way, both tools are
  verified by Go's checksum database, need no hash table here, and are built with
  the pinned Go. That last point matters: golangci-lint refuses a module whose
  Go version is newer than the one it was built with. Do not add either tool as a
  `tool` line in `go.mod`, which would add its dependencies to the repo's own.
- **govulncheck's glob includes `*.go`.** It reports only vulnerable code the
  module can reach, so a new call can fail it with no dependency change.
- **The `tests` glob is everything.** A Go test can read any file in the repo
  (`testdata/`, `//go:embed`), so a narrower glob would skip tests that a change
  can break.

## CI job

These are the **single-slice** jobs. They slot into core's `lint`, `test` and
`security` stages, and call the recipes the hooks call. On GitHub, add every job
you use to `merge-gate`'s `needs:`.

A repo rendered from `templates/` already has core's own `lint` and `test` jobs,
and those reach go through `just lint` and `just test`. There, add only
`go-security`, and prepare core's two jobs:

- **GitHub:** add `- run: just install-golangci-lint` before `just lint`. The
  runner already has a Go, and `GOTOOLCHAIN` makes it fetch the pinned one.
- **GitLab:** set each job's `image:` to the one `go-lint` uses, and put
  `just install-golangci-lint` before `just lint`. Core's default image has no
  go, so without this both jobs fail.

`bin/install-tools.sh` is core's installer. It provides `just`. On GitHub it also
puts the directory that the install recipes write to on PATH.

GitHub Actions — `lint`, `test` and `security` stages:

```yaml
go-lint:
  runs-on: ubuntu-24.04
  steps:
    - uses: actions/checkout@<40-char-sha> # vX.Y.Z
    - run: bash bin/install-tools.sh
    - run: just install-golangci-lint
    - run: just fmt-go-check
    - run: just lint-go

go-test:
  runs-on: ubuntu-24.04
  steps:
    - uses: actions/checkout@<40-char-sha> # vX.Y.Z
    - run: bash bin/install-tools.sh
    - run: just test

go-security:
  runs-on: ubuntu-24.04
  steps:
    - uses: actions/checkout@<40-char-sha> # vX.Y.Z
    - run: bash bin/install-tools.sh
    - run: just install-govulncheck
    - run: just audit-go
```

GitLab CI — `lint`, `test` and `security` stages:

```yaml
go-lint:
  stage: lint
  image: golang:1.27.5-trixie # pinned tag, never :latest
  script:
    - just install-golangci-lint
    - just fmt-go-check
    - just lint-go

go-test:
  stage: test
  image: golang:1.27.5-trixie
  script:
    - just test

go-security:
  stage: security
  image: golang:1.27.5-trixie
  script:
    - just install-govulncheck
    - just audit-go
```

- The GitLab jobs inherit core's `default: before_script`, which runs
  `bin/install-tools.sh`. That script needs a Debian-based image, so do not use
  `-alpine`. It cannot change the job's PATH on GitLab, so `before_script` must
  also run `export PATH="$HOME/.local/bin:$PATH"`, as the rendered one does.
- The image tag is a second copy of the Go pin. Bump it with `go.mod`. Nothing in
  your repo compares the two: on a mismatch, `go` downloads the pinned version and
  the job passes. Check that they match in every change to either, Renovate's
  included. containers-db's `tests/baseline/go-slice.test.sh` compares only the
  copies in this document.
- A vulnerability can be published without any change to the repo, and none of
  these jobs runs on a schedule. Add one. On GitHub, put the `go-security` steps
  in a second workflow with an `on: schedule` cron trigger, and give it the same
  top-level `permissions: contents: read` as the main one (`core.md` § 3). On
  GitLab, create a pipeline schedule in the project's settings.

### Caching

Optional. Without a cache every job works, but downloads the pinned Go if the
runner lacks it, and compiles its tool from source. In one measurement a cached
install took 3 seconds instead of 76 for golangci-lint, and 5 instead of 22 for
govulncheck. The golangci-lint cache is large: about 1 GB before compression.

Cache two directories: `GOMODCACHE` (downloaded modules, and the Go toolchain
itself) and `GOCACHE` (compiled packages).

GitHub Actions — add this step to each Go job, after `bash bin/install-tools.sh`:

```yaml
- uses: actions/cache@<40-char-sha> # vX.Y.Z
  with:
    # Go's default GOMODCACHE and GOCACHE on a Linux runner.
    path: |
      ~/go/pkg/mod
      ~/.cache/go-build
    key: go-${{ runner.os }}-${{ runner.arch }}-${{ github.job }}-${{ hashFiles('go.mod', 'go.sum', 'justfile') }}
    restore-keys: |
      go-${{ runner.os }}-${{ runner.arch }}-${{ github.job }}-
```

GitLab CI — add this hidden job, `extends: .go-cache` to each Go job, and
`.go-cache/` to `.gitignore`:

```yaml
.go-cache:
  variables:
    GOMODCACHE: $CI_PROJECT_DIR/.go-cache/mod
    GOCACHE: $CI_PROJECT_DIR/.go-cache/build
  cache:
    # Core's entry again: a job's cache replaces the default one.
    - key:
        files: [tools.versions, tools.sha256]
      paths: [.tools-cache/]
    - key:
        files: [go.mod, go.sum]
        prefix: $CI_JOB_NAME
      paths: [.go-cache/]
```

- **The key names the job** because each job compiles different packages. With a
  shared key, one job's cache would take the place of another's.
- **On GitHub the key includes the justfile**, which pins the tools. GitHub does
  not save a cache again when its key matched, so without this a new tool version
  would be compiled on every run. GitLab saves after every successful job, so its
  key does not need it.
- **On GitLab the directories are inside the project**, because GitLab caches
  nothing outside it. Keep the leading dot: `./...` skips such a directory, but
  could otherwise lint and test downloaded modules.
- **`go test` can reuse a passing result from the cache.** It reruns a test when
  the code changes, or a file in the module or an environment variable that the
  test read. It does not notice a change anywhere else, such as in a file outside
  the module or a network service: run such tests with `-count=1`.
- **Go trusts what the cache restores.** It checks a module against the checksum
  database when it downloads it, not when a build reuses it, and does not check
  compiled packages. Whoever can write the cache can therefore change the tools:
  anyone who can push, and any test or dependency code that a cached job runs.
  Keep GitLab's separate caches for protected branches on, and do without the
  cache if you do not trust all of these.

## Test framework & runner

Go's built-in `testing` package, run as `go test ./...` **from** the single entry
point `tests/run.sh` (`core.md` § 6), never as a second CI job or hook beside it.
Tests are `*_test.go` beside the code they test.

The run does not use the race detector: `-race` needs a C compiler on Linux and
is slower. A repo with concurrent code adds `just test -race ./...` to a scheduled
run; core's `test` recipe must then pass its arguments on to `tests/run.sh`.

**Selector.** The Go mapping for `test-tiers.md` § The selector contract. It maps
a path to its package, and a package to every package whose tests reach it. The
templates render no selector; until a repo adds one, `tests/run.sh` runs the full
suite, which is always allowed.

| Changed path | Tests selected |
| ------------ | -------------- |
| `<dir>/<file>.go`, except the files in the next row | the package in `<dir>`, and every package with tests that imports it, directly or not, including only from its tests |
| `<dir>/<file>_test.go`, `<dir>/testdata/**` (`.go` files too) | the package in `<dir>` |
| `go.mod`, `go.sum`, `go.work`, shared test helpers (`internal/testutil/**`), `.golangci.yml`, `justfile`, `tests/run.sh`, CI and hook config | **full suite** |
| a deleted path, any path not listed above, or a selection that is empty | **full suite** |

When a path matches two rows, the wider selection wins. A `testdata` file that a
non-test file embeds with `//go:embed` counts as a first-row path. For the first
row, with `pkg` set to the changed package's import path:

```bash
go list -test -f '{{range .Deps}}{{$.ImportPath}} {{.}}{{"\n"}}{{end}}' ./... |
  awk -v pkg="$pkg" '$1 ~ /\.test$/ && $2 == pkg { sub(/\.test$/, "", $1); print $1 }' | sort -u
```

`-test` lists each package's test binary with everything it links, so an import
that appears only in a test counts too. When `go list` fails, select the full
suite: the pipeline alone would hide the failure. Pass the packages to
`tests/run.sh`.

A package without tests is never selected, so the selected run does not notice
when a change stops one from compiling; `just lint-go` does. The mapping also
misses a package that imports the changed one only under other build tags or on
another system, and a test that reads another package's files or runs its program
with `go run`. The full run after merge covers those, as far as it runs on those
systems.

## Size-budget override

`go` — the `per_language.go` key under `review_size_thresholds` in
`check-decomposition/thresholds.yml`.

## Open decisions

- **Where the pins come from.** Baseline pins derive from the catalog, but
  `tools/` has no golangci-lint or govulncheck entry, so both versions are set by
  hand in the justfile. The Go pin is copied by hand too, and is ahead of
  `tools/go/index.json`'s `default_version`: `bin/baseline-pins.sh` (#623) does
  not write this slice. Which golangci-lint fits which Go is tracked in #690.
  Owner: the repo-baseline epic (#557).
- **A vulnerability with no fix.** govulncheck has no ignore list, so a reachable
  vulnerability that no release fixes blocks CI until the code stops calling it.
  The options are to accept that, or to filter `govulncheck -format json` through
  a list of accepted IDs, each with a reason. Owner: the repo-baseline epic (#557).

## Differences from containers

containers has no Go code of its own. It installs Go and its tools into an image
and copies in a starter `golangci.yml`, so it has no hooks, CI jobs or test
runner to compare.

| Area              | containers at `ece35a1a`                         | This slice                       | Why |
| ----------------- | ------------------------------------------------ | -------------------------------- | --- |
| Go version        | 1.27.5, set by the image's `GO_VERSION`          | `go.mod`'s `toolchain` line      | `core.md` § 4: the pin lives in the repo |
| Tool versions     | 33 tools at `@latest`, failures ignored          | two tools, exact pins            | `core.md` § 4, and § 1: a missing tool fails CI |
| Lint config       | v1 schema, which golangci-lint v2 refuses to load | v2 schema                   | joshjhall/containers#2040 |
| `golint`, `scopelint` | enabled                                      | `revive`; nothing for `scopelint` | both were removed. Since Go 1.22 each loop pass has its own variable, so `scopelint`'s bug cannot occur |
| `gofmt`           | run as a linter                                  | its own hook, with `-s`          | `core.md` § 1: formatters auto-fix |
| goimports         | installed                                        | omitted                          | see `## Tools & versions` |
| `misspell`        | enabled                                          | omitted                          | core's typos covers it |
| `gocyclo`, `goconst`, `prealloc` | enabled                           | omitted                          | they report style and guesses rather than bugs |
| `gochecknoglobals`, `gochecknoinits` | enabled                       | omitted                          | they ban ordinary Go, such as a compiled regexp in a package variable |
| `errorlint`, `nolintlint` | not enabled                              | enabled                          | wrapped errors compared with `==`; `//nolint` without a reason |
| Tests exempt from | `gocyclo`, `errcheck`, `gosec`                   | `gosec`                          | an unchecked error in a test can hide a failure |
| govulncheck       | run only by shell helper functions               | `security` stage and pre-push    | `core.md` § 3: the stage includes the dependency audit |

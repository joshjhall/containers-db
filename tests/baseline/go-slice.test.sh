#!/usr/bin/env bash
# Gate: baseline/languages/go.md agrees with itself (#688).
#
# The Go slice has no templates to be compared with, so nothing else would
# notice one of its copies of a version drifting. This checks that:
#
#   - the Go, golangci-lint and govulncheck versions agree everywhere the slice
#     writes them;
#   - .golangci.yml and the Dependabot entry are the expected ones;
#   - the hooks are exactly the expected ones, so gofmt and the tests gain no
#     skip guard and no glob loses a file that changes the result;
#   - the recipes and tests/run.sh call the tools with the right arguments and
#     the pinned Go, and lint-go refuses a golangci-lint that is not the pin;
#   - the test selector's command picks the packages that reach the changed one;
#   - both CI platforms run exactly the expected commands, with nothing allowed
#     to fail or be skipped, and each job installs only the tool it uses;
#   - the cache snippets are the expected ones, and GitLab's keeps core's cache;
#   - the hooks and recipes pass hook-just-gate.sh when added to a rendered
#     justfile.
#
# Each check is a function that prints one line per problem. The fixtures break
# a scratch copy of the slice in one place and assert that the problem is named.
#
# Needs yq (mikefarah v4) and just. It does not run Go.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SLICE="$REPO_ROOT/baseline/languages/go.md"

# shellcheck source=tests/baseline/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
# shellcheck source=tests/baseline/lib/slice-parsers.sh
source "$SCRIPT_DIR/lib/slice-parsers.sh"

test_suite "Go slice self-consistency"

WORKDIR="$(command mktemp -d)"
trap 'command rm -rf "$WORKDIR"' EXIT
"$REPO_ROOT/baseline/templates/render.sh" --slices shell --ci github --out "$WORKDIR/render" >/dev/null

have_tools() {
    local t
    for t in yq just; do
        command -v "$t" >/dev/null 2>&1 || {
            skip_test "$t not installed"
            return 1
        }
    done
}

# go_mod_value <directive> <slice-file> — its value in the go.mod block.
go_mod_value() {
    fence_after_label go.mod "$2" | command awk -v k="$1" '$1 == k { print $2 }'
}

# just_pin <variable> <slice-file> — the version the justfile block gives it.
just_pin() {
    fence_after_label justfile "$2" | command sed -n "s/^$1 := \"\(.*\)\"\$/\1/p"
}

pin_problems() {
    local slice="$1" go floor tool version job image images
    go="$(go_mod_value toolchain "$slice")"
    [[ "$go" =~ ^go[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
        command printf 'go.mod toolchain is not an exact version: "%s"\n' "$go"
    go="${go#go}"
    same "go table row" "$go" "$(table_pin go "$slice")"
    same "gofmt table row" "$go" "$(table_pin gofmt "$slice")"

    # GOTOOLCHAIN falls back to the go line, and `go1.27` names no release.
    floor="$(go_mod_value go "$slice")"
    [[ "$floor" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
        command printf 'go.mod go line is not a full version: "%s"\n' "$floor"
    same "oldest Go table row" "$floor (floor)" "$(table_pin "oldest Go" "$slice")"
    [ "$(command printf '%s\n%s\n' "$floor" "$go" | command sort -V | command head -n 1)" = "$floor" ] ||
        command printf 'toolchain %s is older than the go line %s\n' "$go" "$floor"

    for tool in golangci-lint:golangci_lint_version govulncheck:govulncheck_version; do
        version="$(just_pin "${tool#*:}" "$slice")"
        [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
            command printf '%s pin is not an exact version: "%s"\n' "${tool%%:*}" "$version"
        same "${tool%%:*} table row" "$version" "$(table_pin "${tool%%:*}" "$slice")"
    done

    images="$(slice_ci_images "$slice")"
    [ "$(command printf '%s\n' "$images" | command grep -c .)" -eq 3 ] ||
        command printf 'want 3 GitLab images, got: %s\n' "$images"
    while read -r job image; do
        same "$job image" "golang:$go-trixie" "$image"
    done <<<"$images"
}

# config_problems <slice-file> — compares .golangci.yml and the Dependabot entry
# whole.
config_problems() {
    local want
    want="$(
        command cat <<'EOF'
version "2"
run {"allow-serial-runners":true}
linters.default "standard"
linters.enable ["errorlint","gocritic","gosec","nakedret","nolintlint","revive","unparam"]
linters.settings {"gosec":{"config":{"global":{"nosec":true}}},"nolintlint":{"require-explanation":true,"require-specific":true}}
linters.exclusions {"presets":["comments","common-false-positives","legacy","std-error-handling"],"rules":[{"path":"_test\\.go","linters":["gosec"]}]}
issues {"max-issues-per-linter":0,"max-same-issues":0}
EOF
    )"
    differs .golangci.yml "$want" "$(fence_after_label .golangci.yml "$1" | yq -r '
      to_entries[] | .key as $k | (
        (select($k != "linters") | $k + " " + (.value | to_json(0))),
        (select($k == "linters") | .value | to_entries[] | "linters." + .key + " " + (.value | to_json(0))))')"
    differs dependabot.yml \
        '[{"package-ecosystem":"gomod","directory":"/","schedule":{"interval":"weekly"},"groups":{"gomod":{"patterns":["*"]}}}]' \
        "$(fence_after_label .github/dependabot.yml "$1" | yq -r 'to_json(0)')"
}

# hook_problems <slice-file> — compares every hook whole, so a key or a glob
# that is added, dropped or changed is a problem.
hook_problems() {
    local hooks="$WORKDIR/hooks.yml" want got
    section_yaml "Hook entries" 0 "$1" >"$hooks"
    want="$(
        command cat <<'EOF'
pre-commit keys: commands
pre-push keys: commands
pre-commit.gofmt {"glob":"*.go","run":"just fmt-go {staged_files}","stage_fixed":true}
pre-commit.golangci-lint {"glob":["*.go","go.mod","go.sum",".golangci.yml"],"skip":[{"run":"! command -v golangci-lint >/dev/null 2>&1"}],"run":"just lint-go"}
pre-push.gofmt {"glob":["*.go","go.mod"],"run":"just fmt-go-check"}
pre-push.golangci-lint {"glob":["*.go","go.mod","go.sum",".golangci.yml"],"skip":[{"run":"! command -v golangci-lint >/dev/null 2>&1"}],"run":"just lint-go"}
pre-push.govulncheck {"glob":["*.go","go.mod","go.sum"],"skip":[{"run":"! command -v govulncheck >/dev/null 2>&1"}],"run":"just audit-go"}
pre-push.tests {"glob":"*","run":"just test"}
EOF
    )"
    got="$(
        yq -r 'to_entries[] | .key + " keys: " + (.value | keys | join(" "))' "$hooks"
        yq -r 'to_entries[] | .key as $s | .value.commands | to_entries[]
          | $s + "." + .key + " " + (.value | to_json(0))' "$hooks"
    )"
    differs hook "$want" "$got"
}

# ci_problems <slice-file> — compares every job whole, so an added key, a
# dropped recipe or a floating action is a problem. pin_problems checks the
# image tags, so they are left out here.
ci_problems() {
    local platform n want
    for platform in GitHub GitLab; do
        if [ "$platform" = GitHub ]; then
            n=1
            want="$(
                command cat <<'EOF'
go-lint {"runs-on":"ubuntu-24.04","steps":[{"uses":"actions/checkout@<40-char-sha>"},{"run":"bash bin/install-tools.sh"},{"run":"just install-golangci-lint"},{"run":"just fmt-go-check"},{"run":"just lint-go"}]}
go-test {"runs-on":"ubuntu-24.04","steps":[{"uses":"actions/checkout@<40-char-sha>"},{"run":"bash bin/install-tools.sh"},{"run":"just test"}]}
go-security {"runs-on":"ubuntu-24.04","steps":[{"uses":"actions/checkout@<40-char-sha>"},{"run":"bash bin/install-tools.sh"},{"run":"just install-govulncheck"},{"run":"just audit-go"}]}
EOF
            )"
        else
            # Core's before_script runs bin/install-tools.sh.
            n=2
            want="$(
                command cat <<'EOF'
go-lint {"stage":"lint","script":["just install-golangci-lint","just fmt-go-check","just lint-go"]}
go-test {"stage":"test","script":["just test"]}
go-security {"stage":"security","script":["just install-govulncheck","just audit-go"]}
EOF
            )"
        fi
        section_yaml "CI job" "$n" "$1" >"$WORKDIR/ci.yml"
        differs "$platform" "$want" \
            "$(yq -r 'del(.[].image) | to_entries[] | .key + " " + (.value | to_json(0))' "$WORKDIR/ci.yml")"
    done
}

# cache_problems <slice-file> — compares both cache snippets whole, and the entry
# GitLab's repeats from core with the one the template renders.
cache_problems() {
    local yml="$WORKDIR/cache.yml"
    section_yaml "CI job" 3 "$1" >"$yml"
    differs "GitHub cache" "$(
        command cat <<'EOF'
keys: uses with
uses: actions/cache@<40-char-sha>
path: ~/go/pkg/mod ~/.cache/go-build
key: go-${{ runner.os }}-${{ runner.arch }}-${{ github.job }}-${{ hashFiles('go.mod', 'go.sum', 'justfile') }}
restore-keys: go-${{ runner.os }}-${{ runner.arch }}-${{ github.job }}-
EOF
    )" "$(yq -r '.[] | (
      "keys: " + (keys | join(" ")),
      "uses: " + .uses,
      (.with | to_entries[] | .key + ": " + (.value | trim | split("\n") | join(" "))))' "$yml")"

    section_yaml "CI job" 4 "$1" >"$yml"
    differs "GitLab cache" "$(
        command cat <<'EOF'
.go-cache.variables {"GOMODCACHE":"$CI_PROJECT_DIR/.go-cache/mod","GOCACHE":"$CI_PROJECT_DIR/.go-cache/build"}
.go-cache.cache [{"key":{"files":["tools.versions","tools.sha256"]},"paths":[".tools-cache/"]},{"key":{"files":["go.mod","go.sum"],"prefix":"$CI_JOB_NAME"},"paths":[".go-cache/"]}]
EOF
    )" "$(yq -r 'to_entries[] | .key as $j | .value | to_entries[] | $j + "." + .key + " " + (.value | to_json(0))' "$yml")"
    same "core's cache entry" \
        "$(yq -r '.default.cache | to_json(0)' "$REPO_ROOT/baseline/templates/core/ci/gitlab-ci.yml.tmpl")" \
        "$(yq -r '.[".go-cache"].cache[0] | to_json(0)' "$yml")"
}

# recipe_problems <slice-file> — runs every recipe and tests/run.sh in a scratch
# repo, with tools that only record the Go version and arguments they are given.
recipe_problems() {
    local dir="$WORKDIR/recipes" recipe flag go lint vuln files out
    go="$(go_mod_value toolchain "$1")"
    lint="$(just_pin golangci_lint_version "$1")"
    vuln="$(just_pin govulncheck_version "$1")"
    command rm -rf "$dir"
    command mkdir -p "$dir/bin" "$dir/goroot/bin" "$dir/nogit" "$dir/nogo" "$dir/tmp" "$dir/repo/tests"
    {
        command printf 'set positional-arguments\n\n'
        fence_after_label justfile "$1"
        command printf '\ntest *args:\n    cd / && bash "{{ justfile_directory() }}/tests/run.sh" "$@"\n'
    } >"$dir/repo/justfile"
    fence_after_label go.mod "$1" >"$dir/repo/go.mod"
    fence_after_label tests/run.sh "$1" >"$dir/repo/tests/run.sh"

    # Every tool on PATH is this stub. gofmt on PATH is the wrong one, so it
    # reports itself as such; the right one is in the stub's GOROOT.
    command cat >"$dir/bin/go" <<'EOF'
#!/bin/sh
name="${0##*/}"
case "$name $*" in
    "go env GOROOT")
        echo "$STUB_GOROOT"
        exit 0
        ;;
    "golangci-lint version --short")
        echo "$STUB_LINT_VERSION"
        exit 0
        ;;
    "go install "*) name="GOBIN=$GOBIN go" ;;
esac
case "$0" in
    "$STUB_GOROOT"/*) ;;
    */gofmt) name="gofmt from PATH" ;;
esac
{
    [ . -ef "$STUB_ROOT" ] || printf 'outside the repo root: '
    printf '%s %s' "$GOTOOLCHAIN" "$name"
    for a; do printf '[%s]' "$a"; done
} >>"$STUB_LOG"
# STUB_ONLY limits the failure to calls whose arguments contain it.
case "$*" in
    *"$STUB_ONLY"*) exit "$STUB_EXIT" ;;
esac
EOF
    # Without a template, macOS mktemp ignores TMPDIR, which would hide a leak.
    command printf '#!/bin/sh\nexec "%s" "$TMPDIR/list.XXXXXX"\n' "$(command -v mktemp)" >"$dir/bin/mktemp"
    command printf '#!/bin/sh\nexit 1\n' >"$dir/nogit/git"
    # It prints a usable GOROOT, so only its exit code says that it failed.
    command printf '#!/bin/sh\necho "$STUB_GOROOT"\nexit 1\n' >"$dir/nogo/go"
    command chmod +x "$dir/bin/go" "$dir/bin/mktemp" "$dir/nogit/git" "$dir/nogo/go"
    for out in "$dir/bin/gofmt" "$dir/bin/golangci-lint" "$dir/bin/govulncheck" "$dir/goroot/bin/gofmt"; do
        command cp "$dir/bin/go" "$out"
    done
    export STUB_GOROOT="$dir/goroot" STUB_LINT_VERSION="$lint" TOOLS_BIN="$dir/tools bin"

    repo_git "$dir" init -q
    # gofmt given no files would wait for stdin, so it must not run.
    for recipe in fmt-go fmt-go-check; do
        same "$recipe with no Go files" "(nothing)" "$(recipe_run "$dir" "$recipe" </dev/null)(nothing)"
    done
    command mkdir -p "$dir/repo/pkg"
    command touch "$dir/repo/a b.go" "$dir/repo/pkg/p.go" "$dir/repo/é.go" "$dir/repo/q\"x.go" "$dir/repo/gone.go"
    command ln -s nowhere "$dir/repo/link.go"
    repo_git "$dir" add .
    # Deleted but not staged: git still lists it.
    command rm "$dir/repo/gone.go"
    command touch "$dir/repo/untracked.go"
    files='[a b.go][link.go][pkg/p.go][q"x.go][é.go]'
    for recipe in fmt-go fmt-go-check; do
        flag="[-w]"
        [ "$recipe" = fmt-go ] || flag="[-d]"
        same "$recipe with no arguments" "$go gofmt[-s]${flag}[--]$files" "$(recipe_run "$dir" "$recipe")"
        # Without the file list or the pinned gofmt, a recipe must fail rather
        # than check nothing or run another gofmt.
        for out in nogit nogo; do
            case "$(STUB_PATH="$dir/$out:" recipe_run "$dir" "$recipe")" in
                "just $recipe failed") ;;
                *) command printf '%s does not stop when %s fails\n' "$recipe" "${out#no}" ;;
            esac
        done
    done
    same "fmt-go with one file" "$go gofmt[-s][-w][--][a b.go]" "$(recipe_run "$dir" fmt-go "a b.go")"
    same lint-go "$go golangci-lint[run][./...]" "$(recipe_run "$dir" lint-go)"
    same "lint-go with a v before the version" "$go golangci-lint[run][./...]" \
        "$(STUB_LINT_VERSION="v$lint" recipe_run "$dir" lint-go)"
    same "lint-go with another golangci-lint" "just lint-go failed" \
        "$(STUB_LINT_VERSION="${lint}0" recipe_run "$dir" lint-go)"
    command grep -qF "run 'just install-golangci-lint'" "$dir/stderr" ||
        command printf 'lint-go does not name the recipe that installs the pin\n'
    same audit-go "$go govulncheck[./...]" "$(recipe_run "$dir" audit-go)"
    # Each install recipe installs only its own tool. Without TOOLS_BIN the tools
    # go to core's default directory.
    lint="[github.com/golangci/golangci-lint/v2/cmd/golangci-lint@v$lint]"
    vuln="[golang.org/x/vuln/cmd/govulncheck@v$vuln]"
    out="$go GOBIN=$TOOLS_BIN go[install]"
    same install-golangci-lint "$out$lint" "$(recipe_run "$dir" install-golangci-lint)"
    same install-govulncheck "$out$vuln" "$(recipe_run "$dir" install-govulncheck)"
    same install-go-tools "$out$lint$out$vuln" "$(recipe_run "$dir" install-go-tools)"
    # A failure of either one must reach the caller.
    same "install-go-tools when only golangci-lint fails" "just install-go-tools failed$out$lint" \
        "$(STUB_EXIT=1 STUB_ONLY=golangci-lint recipe_run "$dir" install-go-tools)"
    same "install-go-tools when only govulncheck fails" "just install-go-tools failed$out$lint$out$vuln" \
        "$(STUB_EXIT=1 STUB_ONLY=govulncheck recipe_run "$dir" install-go-tools)"
    out="$go GOBIN=$dir/home/.local/bin go[install]"
    same "install-golangci-lint without TOOLS_BIN" "$out$lint" \
        "$(unset TOOLS_BIN && HOME="$dir/home" recipe_run "$dir" install-golangci-lint)"
    same "install-govulncheck without TOOLS_BIN" "$out$vuln" \
        "$(unset TOOLS_BIN && HOME="$dir/home" recipe_run "$dir" install-govulncheck)"
    same tests/run.sh "$go go[test][./...]" "$(recipe_run "$dir" test)"
    same "tests/run.sh with arguments" "$go go[test][-race][./a b]" "$(recipe_run "$dir" test -race "./a b")"
    for recipe in fmt-go fmt-go-check lint-go audit-go install-golangci-lint install-govulncheck install-go-tools test; do
        case "$(STUB_EXIT=1 recipe_run "$dir" "$recipe")" in
            "just $recipe failed"*) ;;
            *) command printf '%s passes when its tool fails\n' "$recipe" ;;
        esac
    done
    # `go mod tidy` drops a toolchain line equal to the go line.
    command printf 'module m\n\ngo 1.2.3\n' >"$dir/repo/go.mod"
    same "go.mod without a toolchain line" "go1.2.3 govulncheck[./...]" "$(recipe_run "$dir" audit-go)"
    # Go accepts the two lines in either order.
    command printf 'module m\n\ntoolchain go1.2.4\n\ngo 1.2.3\n' >"$dir/repo/go.mod"
    same "go.mod with the toolchain line first" "go1.2.4 govulncheck[./...]" "$(recipe_run "$dir" audit-go)"
    [ -z "$(command ls -A "$dir/tmp")" ] || command printf 'a recipe leaves a temporary file\n'
}

# selector_command_problems <slice-file> — runs the selector's command with a
# `go` that prints a fixed dependency list, in the form go 1.27.5 prints it.
selector_command_problems() {
    local dir="$WORKDIR/selector"
    command mkdir -p "$dir/bin"
    command awk '/^\*\*Selector\.\*\*/ { s = 1 } p && /^```$/ { exit } p { print } s && /^```bash$/ { p = 1 }' "$1" >"$dir/cmd.sh"
    # m/a has a test; m/c imports m/a only from its test; m/b has no test; m/d
    # does not import m/a; m/ax only looks like it. m/c comes first and twice, so
    # the output must be sorted and unique.
    command cat >"$dir/bin/go" <<'EOF'
#!/bin/sh
case "$*" in
    'list -test -f {{range .Deps}}{{$.ImportPath}} {{.}}{{"\n"}}{{end}} ./...') ;;
    *) exit 1 ;;
esac
cat <<'LIST'
m/b m/a
m/c m/b
m/c [m/c.test] m/a
m/c.test m/a
m/c.test m/a [m/c.test]
m/c.test m/c [m/c.test]
m/a.test m/a [m/a.test]
m/a.test testing
m/d.test m/d [m/d.test]
m/d.test m/ax
LIST
EOF
    command chmod +x "$dir/bin/go"
    same "selector for m/a" "m/a m/c" \
        "$(env -u BASH_ENV pkg=m/a PATH="$dir/bin:$PATH" bash "$dir/cmd.sh" | command paste -sd ' ' -)"
}

# layering_problems <slice-file> — hook-just-gate.sh over the slice's hooks and
# a rendered justfile with the slice's recipes added. Empty when it passes.
layering_problems() {
    local dir="$WORKDIR/layer" out
    command mkdir -p "$dir"
    section_yaml "Hook entries" 0 "$1" >"$dir/lefthook.yml"
    {
        command cat "$WORKDIR/render/justfile"
        command printf '\n'
        fence_after_label justfile "$1"
    } >"$dir/justfile"
    out="$("$SCRIPT_DIR/hook-just-gate.sh" "$dir/lefthook.yml" "$dir/justfile" 2>&1)" ||
        command printf 'hook-just-gate.sh failed: %s\n' "$out"
}

# --- The real slice ----------------------------------------------------------

test_slice() {
    have_tools || return 0
    local check
    for check in pin config hook ci cache recipe selector_command layering; do
        assert_output_empty "$("${check}_problems" "$SLICE")" "go.md has no $check problems"
    done
}

# --- Fixtures: every check must fire -----------------------------------------

test_fixture_pins() {
    broken pin_problems 'toolchain go1.27.5' 'toolchain go1.27.6' 'go table row: want "1.27.6", got "1.27.5"'
    broken pin_problems 'toolchain go1.27.5' 'toolchain go1.27.6' 'gofmt table row: want "1.27.6"'
    broken pin_problems 'toolchain go1.27.5' 'toolchain go1.27.6' 'go-security image: want "golang:1.27.6-trixie"'
    broken pin_problems 'toolchain go1.27.5' 'toolchain default' 'toolchain is not an exact version: "default"'
    broken pin_problems 'toolchain go1.27.5' 'toolchain go1.26.9' 'toolchain 1.26.9 is older than the go line'
    broken pin_problems $'\ngo 1.27.0\n' $'\ngo 1.27\n' 'go line is not a full version: "1.27"'
    broken pin_problems $'\ngo 1.27.0\n' $'\ngo 1.26.0\n' 'oldest Go table row: want "1.26.0 (floor)"'
    broken pin_problems 'golangci_lint_version := "2.16.0"' 'golangci_lint_version := "2.17.0"' 'golangci-lint table row: want "2.17.0"'
    broken pin_problems 'golangci_lint_version := "2.16.0"' 'golangci_lint_version := "latest"' 'golangci-lint pin is not an exact version'
    broken pin_problems 'govulncheck_version := "1.11.0"' 'govulncheck_version := "1.12.0"' 'govulncheck table row: want "1.12.0"'
    broken pin_problems 'image: golang:1.27.5-trixie' 'image: golang:1.27-trixie' 'go-lint image: want'
    broken pin_problems 'image: golang:1.27.5-trixie' 'img: x' 'want 3 GitLab images'
}

test_fixture_config() {
    have_tools || return 0
    broken config_problems 'version: "2"' 'version: "1"' '.golangci.yml: -version "2"'
    broken config_problems 'default: standard' 'default: none' '.golangci.yml: -linters.default'
    broken config_problems $'    - gosec\n' '' '.golangci.yml: -linters.enable'
    broken config_problems 'require-explanation: true' 'require-explanation: false' '.golangci.yml: -linters.settings'
    broken config_problems 'nosec: true' 'nosec: false' '.golangci.yml: -linters.settings'
    broken config_problems 'path: _test\.go' 'path: .*' '.golangci.yml: -linters.exclusions'
    broken config_problems '  max-same-issues: 0' '  max-same-issues: 3' '.golangci.yml: -issues'
    broken config_problems 'package-ecosystem: gomod' 'package-ecosystem: npm' 'dependabot.yml: -['
    broken config_problems 'allow-serial-runners: true' 'tests: false' '.golangci.yml: -run'
}

test_fixture_hooks() {
    have_tools || return 0
    local guard=$'skip:\n        - run: "! command -v go >/dev/null 2>&1"\n      '
    local lint_guard=$'      skip:\n        - run: "! command -v golangci-lint >/dev/null 2>&1"\n'
    broken hook_problems 'run: just fmt-go {' "${guard}run: just fmt-go {" 'hook: +pre-commit.gofmt {"glob":"*.go","skip"'
    broken hook_problems 'run: just fmt-go-check' "${guard}run: just fmt-go-check" 'hook: -pre-push.gofmt'
    broken hook_problems 'run: just test' "${guard}run: just test" 'hook: +pre-push.tests {"glob":"*","skip"'
    broken hook_problems "$lint_guard" '' 'hook: -pre-commit.golangci-lint'
    broken hook_problems $'govulncheck:\n      glob:\n        - "*.go"\n' $'govulncheck:\n      glob:\n' 'hook: -pre-push.govulncheck'
    broken hook_problems 'command -v govulncheck' 'command -v golangci-lint' 'hook: -pre-push.govulncheck'
    broken hook_problems $'        - ".golangci.yml"\n' '' 'hook: -pre-commit.golangci-lint'
    broken hook_problems $'      stage_fixed: true\n' '' 'hook: -pre-commit.gofmt'
    broken hook_problems $'pre-push:\n  commands:' $'pre-push:\n  skip: true\n  commands:' 'hook: -pre-push keys: commands'
}

test_fixture_ci() {
    have_tools || return 0
    broken ci_problems '    - run: just audit-go' '    - run: just audit-go || true' 'GitHub: +go-security'
    broken ci_problems $'    - run: just fmt-go-check\n' '' 'GitHub: -go-lint'
    broken ci_problems 'actions/checkout@<40-char-sha>' 'actions/checkout@main' 'GitHub: +go-lint'
    broken ci_problems '    - run: just test' $'    - run: just test\n      continue-on-error: true' 'GitHub: +go-test'
    broken ci_problems $'    - just lint-go\n' '' 'GitLab: -go-lint'
    broken ci_problems '  stage: security' $'  stage: security\n  allow_failure: true' 'GitLab: +go-security'
    broken ci_problems '  stage: security' '  stage: test' 'GitLab: +go-security'
    # `- run: just` is GitHub's form and `    - just` GitLab's.
    broken ci_problems $'    - run: just install-golangci-lint\n' $'    - run: just install-go-tools\n' 'GitHub: +go-lint'
    broken ci_problems '    - run: just install-govulncheck' '    - run: just install-go-tools' 'GitHub: +go-security'
    broken ci_problems '    - just install-golangci-lint' '    - just install-go-tools' 'GitLab: +go-lint'
    broken ci_problems '    - just install-govulncheck' '    - just install-go-tools' 'GitLab: +go-security'
}

test_fixture_cache() {
    have_tools || return 0
    broken cache_problems 'actions/cache@<40-char-sha>' 'actions/cache@main' 'GitHub cache: +uses: actions/cache@main'
    broken cache_problems '- uses: actions/cache@' $'- if: false\n  uses: actions/cache@' 'GitHub cache: +keys: if uses with'
    broken cache_problems $'      ~/go/pkg/mod\n' '' 'GitHub cache: -path:'
    broken cache_problems $'      ~/.cache/go-build\n' '' 'GitHub cache: -path:'
    broken cache_problems ", 'justfile')" ')' 'GitHub cache: -key:'
    broken cache_problems '-${{ github.job }}-${{ hashFiles' '-${{ hashFiles' 'GitHub cache: -key:'
    broken cache_problems $'${{ github.job }}-\n' $'\n' 'GitHub cache: -restore-keys:'
    broken cache_problems $'.go-cache:\n' $'.go-cache:\n  allow_failure: true\n' 'GitLab cache: +.go-cache.allow_failure'
    broken cache_problems '$CI_PROJECT_DIR/.go-cache/mod' '$CI_PROJECT_DIR/go-cache/mod' 'GitLab cache: -.go-cache.variables'
    broken cache_problems $'    GOCACHE: $CI_PROJECT_DIR/.go-cache/build\n' '' 'GitLab cache: -.go-cache.variables'
    broken cache_problems '[go.mod, go.sum]' '[go.mod]' 'GitLab cache: -.go-cache.cache'
    broken cache_problems $'        prefix: $CI_JOB_NAME\n' '' 'GitLab cache: -.go-cache.cache'
    broken cache_problems '[tools.versions, tools.sha256]' '[tools.versions]' "core's cache entry: want"
    broken cache_problems $'    - key:\n        files: [tools.versions, tools.sha256]\n      paths: [.tools-cache/]\n' '' "core's cache entry: want"
}

test_fixture_recipes() {
    have_tools || return 0
    local list="git ls-files -z '*.go' >\"\$list\"" at
    broken recipe_problems 'export GOTOOLCHAIN' 'GOTOOLCHAIN' 'lint-go: want "go1.27.5 golangci-lint'
    broken recipe_problems '$1 == "go" && v == "" { v = "go" $2 } ' '' 'go.mod without a toolchain line: want'
    broken recipe_problems '$1 == "go" && v == ""' '$1 == "go"' 'go.mod with the toolchain line first: want'
    broken recipe_problems '"$goroot/bin/gofmt" -s -w' 'gofmt -s -w' 'gofmt from PATH'
    broken recipe_problems '"$goroot/bin/gofmt" -s -d' 'gofmt -s -d' 'gofmt from PATH'
    broken recipe_problems '"$goroot/bin/gofmt" -s -w -- "$@"' '"$goroot/bin/gofmt" -s -w -- $@' 'fmt-go with one file: want'
    broken recipe_problems '"$goroot/bin/gofmt" -s -d' '"$goroot/bin/gofmt" -s -l' 'fmt-go-check with no arguments: want'
    broken recipe_problems '[ "$#" -eq 0 ] || "$goroot/bin/gofmt" -s -w' '"$goroot/bin/gofmt" -s -w' 'fmt-go with no Go files: want'
    broken recipe_problems '[ "$#" -eq 0 ] || "$goroot/bin/gofmt" -s -d' '"$goroot/bin/gofmt" -s -d' 'fmt-go-check with no Go files: want'
    broken recipe_problems 'gofmt" -s -w -- "$@"' 'gofmt" -s -w -- "$@" || true' 'fmt-go passes when its tool fails'
    broken recipe_problems 'gofmt" -s -d -- "$@"' 'gofmt" -s -d -- "$@" || true' 'fmt-go-check passes when its tool fails'
    broken recipe_problems 'goroot="$(go env GOROOT)"' 'goroot="$(go env GOROOT || true)"' 'fmt-go does not stop when go fails'
    broken recipe_problems $'goroot="$(go env GOROOT)"\n    # -d' $'goroot="$(go env GOROOT || true)"\n    # -d' 'fmt-go-check does not stop when go fails'
    # The first match is in fmt-go; `\n    ` and four spaces reach fmt-go-check's.
    for at in 'fmt-go|        ' $'fmt-go-check|\n    '; do
        broken recipe_problems "${at#*|}$list" "${at#*|}$list || true" "${at%%|*} does not stop when git fails"
        broken recipe_problems "${at#*|}while IFS= read -r -d '' f; do if [ -e \"\$f\" ] || [ -L \"\$f\" ]" \
            "${at#*|}while IFS= read -r -d '' f; do if [ -n \"\$f\" ]" "${at%%|*} with no arguments: want"
        broken recipe_problems "${at#*|}trap 'rm -f \"\$list\"' EXIT" "${at#*|}:" 'a recipe leaves a temporary file'
    done
    broken recipe_problems '"${have#v}" !=' '"$have" !=' 'lint-go with a v before the version: want'
    broken recipe_problems $'        exit 1\n    fi\n    golangci-lint' $'    fi\n    golangci-lint' 'lint-go with another golangci-lint: want'
    broken recipe_problems "run 'just install-golangci-lint'" "run 'just install-go-tools'" 'lint-go does not name the recipe'
    broken recipe_problems 'golangci-lint run ./...' 'golangci-lint run ./... || true' 'lint-go passes when its tool fails'
    broken recipe_problems '    govulncheck ./...' '    -govulncheck ./...' 'audit-go passes when its tool fails'
    broken recipe_problems 'golangci-lint@v{{ golangci_lint_version }}' 'golangci-lint@latest' 'install-golangci-lint: want'
    broken recipe_problems 'govulncheck@v{{ govulncheck_version }}' 'govulncheck@latest' 'install-govulncheck: want'
    broken recipe_problems 'install-go-tools: install-golangci-lint install-govulncheck' 'install-go-tools: install-golangci-lint' 'install-go-tools: want'
    broken recipe_problems 'install-go-tools: install-golangci-lint install-govulncheck' 'install-go-tools: install-govulncheck' 'install-go-tools: want'
    for at in install-golangci-lint install-govulncheck; do
        broken recipe_problems "$at:"$'\n    GOBIN="${TOOLS_BIN:-$HOME/.local/bin}"' "$at:"$'\n    GOBIN="$HOME/bin"' "$at: want"
        broken recipe_problems "$at:"$'\n    GOBIN="${TOOLS_BIN:-$HOME/.local/bin}"' "$at:"$'\n    GOBIN="${TOOLS_BIN:-$HOME/bin}"' "$at without TOOLS_BIN: want"
        # A leading `-` makes just ignore the failure.
        broken recipe_problems "$at:"$'\n    GOBIN' "$at:"$'\n    -GOBIN' "$at passes when its tool fails"
        broken recipe_problems "$at:"$'\n    GOBIN' "$at:"$'\n    -GOBIN' "install-go-tools when only ${at#install-} fails: want"
    done
    # Installing the other tool as well is what the separate recipes prevent.
    broken recipe_problems $'\ninstall-golangci-lint:' $'\ninstall-golangci-lint: install-govulncheck' 'install-golangci-lint: want'
    broken recipe_problems $'\ninstall-govulncheck:' $'\ninstall-govulncheck: install-golangci-lint' 'install-govulncheck: want'
    broken recipe_problems '|| set -- ./...' '|| :' 'tests/run.sh: want'
    broken recipe_problems 'go test "$@"' 'go test ./...' 'tests/run.sh with arguments: want'
    broken recipe_problems 'go test "$@"' 'go test "$@" || true' 'test passes when its tool fails'
    broken recipe_problems $'cd "$ROOT"\n' '' 'outside the repo root: '
}

test_fixture_selector() {
    broken selector_command_problems 'go list -test -f' 'go list -f' 'selector for m/a: want'
    broken selector_command_problems 'range .Deps' 'range .Imports' 'selector for m/a: want'
    broken selector_command_problems ' | sort -u' '' 'selector for m/a: want'
    broken selector_command_problems '$1 ~ /\.test$/ && ' '' 'selector for m/a: want'
    broken selector_command_problems '$2 == pkg' '$2 ~ pkg' 'selector for m/a: want'
    broken selector_command_problems 'sub(/\.test$/, "", $1); ' '' 'selector for m/a: want'
}

test_fixture_layering() {
    have_tools || return 0
    broken layering_problems 'run: just lint-go' 'run: golangci-lint run' 'does not call just: golangci-lint run'
    broken layering_problems "git ls-files -z '*.go'" "git ls-files -z 'src/*.go'" "!= recipe 'fmt-go'"
    broken layering_problems 'audit-go:' 'audit-golang:' "calls recipe 'audit-go', which the justfile does not define"
}

run_test test_slice "The slice agrees with itself"
run_test test_fixture_pins "Fixture: each version mismatch is reported"
run_test test_fixture_config "Fixture: a weakened lint config is reported"
run_test test_fixture_hooks "Fixture: a wrong guard, glob or stage is reported"
run_test test_fixture_ci "Fixture: a weakened or skippable CI job is reported"
run_test test_fixture_cache "Fixture: a cache that misses a directory or a key file is reported"
run_test test_fixture_recipes "Fixture: a recipe with the wrong arguments is reported"
run_test test_fixture_selector "Fixture: a selector command that picks the wrong packages is reported"
run_test test_fixture_layering "Fixture: a hook that bypasses just is reported"

generate_report

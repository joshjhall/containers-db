#!/usr/bin/env bash
# Gate: baseline/languages/rust.md agrees with itself (#684).
#
# The Rust slice has no templates to be compared with, so nothing else would
# notice one of its copies of a version drifting. This checks that:
#
#   - the toolchain, MSRV, edition and cargo-deny versions agree everywhere the
#     slice writes them;
#   - the lint levels, rustfmt settings and cargo-deny policy are the expected
#     ones;
#   - the hooks are exactly the expected ones, so no cargo, clippy or rustfmt
#     hook gains a skip guard and no glob loses a file that changes the result;
#   - each member crate opts in to the workspace's lints, edition and MSRV;
#   - the recipes and tests/run.sh call rustfmt and cargo with the right
#     arguments;
#   - both CI platforms run exactly the expected commands, with nothing allowed
#     to fail or be skipped;
#   - the hooks and recipes pass hook-just-gate.sh when added to a rendered
#     justfile.
#
# Each check is a function that prints one line per problem. The fixtures break
# a scratch copy of the slice in one place and assert that the problem is named.
#
# Needs yq (mikefarah v4) and just.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SLICE="$REPO_ROOT/baseline/languages/rust.md"

# shellcheck source=tests/baseline/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
# shellcheck source=tests/baseline/lib/slice-parsers.sh
source "$SCRIPT_DIR/lib/slice-parsers.sh"

test_suite "Rust slice self-consistency"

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

# toml_value <key> — the first `<key> = "<value>"` on stdin, unquoted.
toml_value() {
    local line
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            "$1 = \""*'"')
                line="${line#*\"}"
                command printf '%s\n' "${line%\"}"
                return 0
                ;;
        esac
    done
}

# section_yaml <heading> <n> <slice-file>
# Prints the <n>th ```yaml fence under `## <heading>`, or every one when <n> is 0.
section_yaml() {
    local heading="$1" want="$2" line fence="" in_section=0 capture=0 n=0
    while IFS= read -r line || [ -n "$line" ]; do
        if [ -n "$fence" ]; then
            if fence_closes "$fence" "$line"; then
                fence="" capture=0
            elif [ "$capture" -eq 1 ]; then
                command printf '%s\n' "$line"
            fi
            continue
        fi
        fence_run "$line"
        if [ -n "$FENCE_RUN" ]; then
            fence="$FENCE_RUN"
            if [ "$in_section" -eq 1 ] && [ "$FENCE_REST" = yaml ]; then
                n=$((n + 1))
                if [ "$want" -eq 0 ] || [ "$want" -eq "$n" ]; then capture=1; fi
            fi
            continue
        fi
        case "$line" in
            "## $heading") in_section=1 ;;
            '## '*) in_section=0 ;;
        esac
    done <"$3"
}

# same <what> <want> <got> — prints a problem unless both are set and equal.
# Two values that both vanished would compare equal, so empty is a problem too.
same() {
    [ -n "$2" ] && [ "$2" = "$3" ] || command printf '%s: want "%s", got "%s"\n' "$1" "$2" "$3"
}

pin_problems() {
    local slice="$1" toolchain channel cargo msrv job image images row
    toolchain="$(fence_after_label rust-toolchain.toml "$slice")"
    channel="$(command printf '%s\n' "$toolchain" | toml_value channel)"
    [[ "$channel" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
        command printf 'toolchain channel is not an exact version: "%s"\n' "$channel"
    for row in rust clippy rustfmt; do
        same "$row table row" "$channel" "$(table_pin "$row" "$slice")"
    done
    for row in clippy rustfmt; do
        case "$toolchain" in
            *"\"$row\""*) ;;
            *) command printf 'rust-toolchain.toml does not install %s\n' "$row" ;;
        esac
    done
    images="$(slice_ci_images "$slice")"
    [ "$(command printf '%s\n' "$images" | command grep -c .)" -eq 3 ] ||
        command printf 'want 3 GitLab images, got: %s\n' "$images"
    while read -r job image; do
        same "$job image" "rust:$channel-slim-trixie" "$image"
    done <<<"$images"

    cargo="$(fence_after_label Cargo.toml "$slice")"
    msrv="$(command printf '%s\n' "$cargo" | toml_value rust-version)"
    same "clippy.toml msrv" "$msrv" "$(fence_after_label clippy.toml "$slice" | toml_value msrv)"
    same "MSRV table row" "$msrv (floor)" "$(table_pin MSRV "$slice")"
    [ "$(command printf '%s\n%s\n' "$msrv" "$channel" | command sort -V | command head -n 1)" = "$msrv" ] ||
        command printf 'toolchain %s is older than the MSRV %s\n' "$channel" "$msrv"
    same ".rustfmt.toml edition" "$(command printf '%s\n' "$cargo" | toml_value edition)" \
        "$(fence_after_label .rustfmt.toml "$slice" | toml_value edition)"
    same "cargo-deny table row" \
        "$(fence_after_label justfile "$slice" | command sed -n 's/^cargo_deny_version := "\(.*\)"$/\1/p')" \
        "$(table_pin cargo-deny "$slice")"
}

# differs <what> <want> <got> — prints the changed lines, or nothing when equal.
# `-` is expected and missing, `+` is present and not expected.
differs() {
    local out line
    out="$(command diff -U0 <(command printf '%s\n' "$2") <(command printf '%s\n' "$3"))" && return 0
    while IFS= read -r line; do
        case "$line" in
            '--- '* | '+++ '* | '@@ '*) ;;
            *) command printf '%s: %s\n' "$1" "$line" ;;
        esac
    done <<<"$out"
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
pre-commit.rustfmt {"glob":"*.rs","run":"just fmt-rs {staged_files}","stage_fixed":true}
pre-commit.clippy {"glob":["*.rs","*Cargo.toml","Cargo.lock","clippy.toml","rust-toolchain.toml",".cargo/*"],"run":"just lint-rs"}
pre-push.rustfmt {"glob":["*.rs",".rustfmt.toml","rust-toolchain.toml"],"run":"just fmt-rs-check"}
pre-push.clippy {"glob":["*.rs","*Cargo.toml","Cargo.lock","clippy.toml","rust-toolchain.toml",".cargo/*"],"run":"just lint-rs"}
pre-push.cargo-deny {"glob":["*Cargo.toml","Cargo.lock","deny.toml"],"skip":[{"run":"! command -v cargo-deny >/dev/null 2>&1"}],"run":"just deny-rs"}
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

# ci_problems <slice-file> — compares everything each job runs, on what and in
# which stage, so a dropped recipe, an unpinned install, a floating action or an
# added `|| true` is a problem. pin_problems checks the image tags.
ci_problems() {
    local platform n job want got key keys
    for platform in GitHub GitLab; do
        n=1
        [ "$platform" = GitHub ] || n=2
        section_yaml "CI job" "$n" "$1" >"$WORKDIR/ci.yml"
        want="$(
            command cat <<'EOF'
rust-lint: bash bin/install-tools.sh
rust-lint: rustup toolchain install
rust-lint: just fmt-rs-check
rust-lint: just lint-rs
rust-test: bash bin/install-tools.sh
rust-test: rustup toolchain install
rust-test: just test
rust-security: bash bin/install-tools.sh
rust-security: rustup toolchain install
rust-security: deny_version="$(just --evaluate cargo_deny_version)" || exit 1
rust-security: cargo install --locked "cargo-deny@$deny_version"
rust-security: just deny-rs
EOF
        )"
        if [ "$platform" = GitHub ]; then
            for job in rust-lint rust-test rust-security; do
                want="${want/"$job: bash"/"$job on ubuntu-24.04"$'\n'"$job: uses actions/checkout@<40-char-sha>"$'\n'"$job: bash"}"
            done
        else
            # Core's before_script runs the installer.
            for job in rust-lint rust-test rust-security; do
                want="${want/"$job: bash bin/install-tools.sh"/"$job stage ${job#rust-}"}"
            done
        fi
        # Each step becomes one `run`, so the order of the steps is compared too.
        got="$(yq -r 'with(.[].steps[] | select(has("uses")); .run = "uses " + .uses)
          | to_entries[] | .key as $j | .value | (
            (select(has("runs-on")) | $j + " on " + .["runs-on"]),
            (select(has("stage")) | $j + " stage " + .stage),
            (((.steps // [])[].run, (.script // [])[]) | sub("\n$"; "") | split("\n") | .[] | $j + ": " + .)
          )' "$WORKDIR/ci.yml")"
        differs "$platform" "$want" "$got"
        # Only these keys are allowed: any other (if, rules, allow_failure,
        # before_script, ...) could skip a check or let it fail.
        # yq fails on an entry that is not a map, and that is a problem as well.
        keys="$(yq -r '(.[] | keys | .[] | select(test("^(runs-on|steps|stage|image|script)$") | not)),
          (.[].steps // [] | .[] | keys | .[] | select(test("^(uses|name|run)$") | not))' "$WORKDIR/ci.yml" 2>/dev/null)" ||
            command printf '%s has an entry that is not a job\n' "$platform"
        while IFS= read -r key; do
            [ -z "$key" ] || command printf '%s has an unexpected key: %s\n' "$platform" "$key"
        done <<<"$keys"
    done
}

# config_problems <slice-file> — compares the policy values whole. The versions
# and editions are left out, because pin_problems compares those.
config_problems() {
    local want got label
    want="$(
        command cat <<'EOF'
rust-toolchain.toml {"profile":"minimal","components":["clippy","rustfmt"]}
Cargo.toml workspace {"resolver":"3","members":["crates/*"]}
Cargo.toml lints {"rust":{"unsafe_code":"forbid"},"clippy":{"all":"warn","pedantic":"warn","nursery":"warn"}}
clippy.toml {}
.rustfmt.toml {"max_width":100,"tab_spaces":4,"use_small_heuristics":"Max"}
deny.toml graph {"all-features":true}
deny.toml output {"feature-depth":1}
deny.toml advisories {"version":2,"yanked":"deny","ignore":[]}
deny.toml licenses {"version":2,"allow":["MIT","Apache-2.0","Apache-2.0 WITH LLVM-exception","BSD-2-Clause","BSD-3-Clause","ISC","Unicode-3.0","Zlib"],"confidence-threshold":0.8,"exceptions":[]}
deny.toml bans {"multiple-versions":"warn","wildcards":"deny","allow-wildcard-paths":true,"highlight":"all","workspace-default-features":"allow","external-default-features":"allow","allow":[],"deny":[],"skip":[],"skip-tree":[]}
deny.toml sources {"unknown-registry":"deny","unknown-git":"deny","allow-registry":["https://github.com/rust-lang/crates.io-index"],"allow-git":[]}
EOF
    )"
    for label in rust-toolchain.toml Cargo.toml clippy.toml .rustfmt.toml deny.toml; do
        fence_after_label "$label" "$1" >"$WORKDIR/$label"
    done
    got="$(
        yq -p toml -o yaml '"rust-toolchain.toml " + (.toolchain | del(.channel) | to_json(0))' "$WORKDIR/rust-toolchain.toml"
        yq -p toml -o yaml '"Cargo.toml workspace " + (.workspace | del(.package) | del(.lints) | to_json(0))' "$WORKDIR/Cargo.toml"
        yq -p toml -o yaml '"Cargo.toml lints " + (.workspace.lints | to_json(0))' "$WORKDIR/Cargo.toml"
        yq -p toml -o yaml 'del(.msrv) | "clippy.toml " + (. | to_json(0))' "$WORKDIR/clippy.toml"
        yq -p toml -o yaml 'del(.edition) | ".rustfmt.toml " + (. | to_json(0))' "$WORKDIR/.rustfmt.toml"
        yq -p toml -o yaml 'to_entries[] | "deny.toml " + .key + " " + (.value | to_json(0))' "$WORKDIR/deny.toml"
    )"
    differs config "$want" "$got"
}

# member_problems <slice-file> — a member crate without these lines silently
# escapes the workspace's lints, edition or MSRV.
member_problems() {
    local key
    fence_after_label 'crates/<name>/Cargo.toml' "$1" >"$WORKDIR/member.toml"
    for key in package.edition package.rust-version lints; do
        same "member $key.workspace" true "$(yq -p toml -o json ".$key.workspace" "$WORKDIR/member.toml")"
    done
}

# recipe_problems <slice-file> — runs every recipe and tests/run.sh in a scratch
# repo, with a rustfmt and a cargo that only record their arguments.
recipe_problems() {
    local dir="$WORKDIR/fmt" recipe flag got
    command rm -rf "$dir"
    command mkdir -p "$dir/bin" "$dir/repo/tests" "$dir/tmp"
    fence_after_label justfile "$1" >"$dir/recipes"
    { command printf 'set positional-arguments\n\n' && command cat "$dir/recipes"; } >"$dir/repo/justfile"
    command printf '\ntest *args:\n    cd / && bash "{{ justfile_directory() }}/tests/run.sh" "$@"\n' >>"$dir/repo/justfile"
    fence_after_label tests/run.sh "$1" >"$dir/repo/tests/run.sh"
    command printf '#!/bin/sh\n{ [ . -ef "$STUB_ROOT" ] || printf "outside the repo root: "; printf %%s "${0##*/}"; for a; do printf "[%%s]" "$a"; done; } >>"$STUB_LOG"\nexit "$STUB_EXIT"\n' >"$dir/bin/rustfmt"
    command chmod +x "$dir/bin/rustfmt"
    command cp "$dir/bin/rustfmt" "$dir/bin/cargo"
    # Without a template, macOS mktemp ignores TMPDIR, which would hide a leak.
    command printf '#!/bin/sh\nexec "%s" "$TMPDIR/list.XXXXXX"\n' "$(command -v mktemp)" >"$dir/bin/mktemp"
    command chmod +x "$dir/bin/mktemp"
    command mkdir -p "$dir/nogit"
    command printf '#!/bin/sh\nexit 1\n' >"$dir/nogit/git"
    command chmod +x "$dir/nogit/git"
    repo_git "$dir" init -q
    for recipe in fmt-rs fmt-rs-check; do
        flag=""
        [ "$recipe" = fmt-rs ] || flag="[--check]"
        repo_git "$dir" rm -rq --cached --ignore-unmatch .
        got="$(recipe_run "$dir" "$recipe")"
        [ -z "$got" ] || command printf '%s with no Rust files ran rustfmt: %s\n' "$recipe" "$got"
        command mkdir -p "$dir/repo/src"
        command touch "$dir/repo/a b.rs" "$dir/repo/src/lib.rs" "$dir/repo/untracked.rs" "$dir/repo/é.rs" "$dir/repo/q\"x.rs" "$dir/repo/gone.rs"
        command ln -sf nowhere "$dir/repo/link.rs"
        repo_git "$dir" add "a b.rs" src/lib.rs é.rs 'q"x.rs' gone.rs link.rs
        # Deleted but not staged: git still lists it.
        command rm "$dir/repo/gone.rs"
        same "$recipe with no arguments" "rustfmt${flag}[--][a b.rs][link.rs][q\"x.rs][src/lib.rs][é.rs]" "$(recipe_run "$dir" "$recipe")"
    done
    same "fmt-rs with one file" "rustfmt[--][a b.rs]" "$(recipe_run "$dir" fmt-rs "a b.rs")"
    same lint-rs "cargo[clippy][--workspace][--all-targets][--locked][--][-D][warnings]" "$(recipe_run "$dir" lint-rs)"
    same deny-rs "cargo[deny][--locked][check]" "$(recipe_run "$dir" deny-rs)"
    same tests/run.sh "cargo[test][--workspace][--locked]" "$(recipe_run "$dir" test)"
    same "tests/run.sh with an argument" "cargo[test][--workspace][--locked][a b]" "$(recipe_run "$dir" test "a b")"
    for recipe in fmt-rs fmt-rs-check lint-rs deny-rs test; do
        case "$(STUB_EXIT=1 recipe_run "$dir" "$recipe")" in
            "just $recipe failed"*) ;;
            *) command printf '%s passes when its tool fails\n' "$recipe" ;;
        esac
    done
    # Without the file list, a recipe must fail rather than check nothing.
    for recipe in fmt-rs fmt-rs-check; do
        case "$(STUB_PATH="$dir/nogit:" recipe_run "$dir" "$recipe")" in
            "just $recipe failed"*) ;;
            *) command printf '%s passes when git fails\n' "$recipe" ;;
        esac
    done
    [ -z "$(command ls -A "$dir/tmp")" ] || command printf 'a recipe leaves a temporary file\n'
}

repo_git() { (cd "$1/repo" && shift && env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git "$@"); }

# recipe_run <dir> <recipe> [args] — prints the arguments the stub was given,
# after `just <recipe> failed` if it did. STUB_EXIT is the stub's exit code;
# STUB_PATH goes in front of PATH. `test` starts run.sh from /, and the stub says
# so when it is not called in the repo root.
# BASH_ENV is unset because a startup file that rebuilds PATH would hide it.
recipe_run() {
    local dir="$1"
    shift
    : >"$dir/log"
    (cd "$dir/repo" && env -u BASH_ENV -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE \
        TMPDIR="$dir/tmp" STUB_ROOT="$dir/repo" STUB_LOG="$dir/log" STUB_EXIT="${STUB_EXIT:-0}" PATH="${STUB_PATH:-}$dir/bin:$PATH" just "$@" >/dev/null 2>&1) ||
        command printf 'just %s failed' "$*"
    command cat "$dir/log"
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

# parse_problems <slice-file>
parse_problems() {
    local label block="$WORKDIR/block"
    for label in rust-toolchain.toml Cargo.toml 'crates/<name>/Cargo.toml' clippy.toml .rustfmt.toml deny.toml tests/run.sh; do
        fence_after_label "$label" "$1" >"$block"
        [ -s "$block" ] || {
            command printf '%s has no block\n' "$label"
            continue
        }
        case "$label" in
            *.toml) yq -p toml -o json "$block" >/dev/null 2>&1 ;;
            *) bash -n "$block" 2>/dev/null ;;
        esac || command printf '%s does not parse\n' "$label"
    done
}

# --- The real slice ----------------------------------------------------------

test_slice_pins() {
    assert_output_empty "$(pin_problems "$SLICE")" "rust.md's versions agree with each other"
}

test_slice_hooks() {
    have_tools || return 0
    assert_output_empty "$(hook_problems "$SLICE")" "The hooks are exactly the expected ones"
}

test_slice_ci() {
    have_tools || return 0
    assert_output_empty "$(ci_problems "$SLICE")" "Both platforms run exactly the expected commands"
}

test_slice_layering() {
    have_tools || return 0
    assert_output_empty "$(layering_problems "$SLICE")" "The hooks and recipes pass hook-just-gate.sh"
}

test_slice_config() {
    have_tools || return 0
    assert_output_empty "$(config_problems "$SLICE")" "The policy values are the expected ones"
}

test_slice_member() {
    have_tools || return 0
    assert_output_empty "$(member_problems "$SLICE")" "Member crates inherit the workspace's settings"
}

test_slice_recipes() {
    have_tools || return 0
    assert_output_empty "$(recipe_problems "$SLICE")" "The recipes call rustfmt and cargo with the right arguments"
}

test_slice_blocks_parse() {
    have_tools || return 0
    assert_output_empty "$(parse_problems "$SLICE")" "Every config block is present and parses"
}

# --- Fixtures: every check must fire -----------------------------------------

# broken <check> <old> <new> <expected problem>
# Replaces the first <old> in a scratch copy of the slice and asserts <check>
# reports <expected problem>. A replacement that changes nothing is a test bug.
broken() {
    local text copy="$WORKDIR/broken.md"
    text="$(command cat "$SLICE")"
    case "$text" in
        *"$2"*) ;;
        *)
            _fail "fixture target not found in rust.md: $2"
            return 0
            ;;
    esac
    command printf '%s\n' "${text%%"$2"*}$3${text#*"$2"}" >"$copy"
    assert_contains "$("$1" "$copy")" "$4" "$1 reports: $4"
}

test_fixture_pins() {
    broken pin_problems 'channel = "1.99.0"' 'channel = "1.99.1"' 'rust table row: want "1.99.1"'
    broken pin_problems 'channel = "1.99.0"' 'channel = "stable"' 'not an exact version: "stable"'
    broken pin_problems 'channel = "1.99.0"' 'channel = "1.98.0"' 'older than the MSRV'
    broken pin_problems '["clippy", "rustfmt"]' '["rustfmt"]' 'does not install clippy'
    broken pin_problems '["clippy", "rustfmt"]' '["clippy"]' 'does not install rustfmt'
    broken pin_problems '| lint                          | 1.99.0' '| lint | 1.98.0' 'clippy table row: want'
    broken pin_problems '| format (auto-fix)             | 1.99.0' '| format | 1.98.0' 'rustfmt table row: want'
    broken pin_problems 'image: rust:1.99.0-slim-trixie' 'image: rust:1.98.0-slim-trixie' 'rust-lint image: want'
    broken pin_problems 'image: rust:1.99.0-slim-trixie' 'img: x' 'want 3 GitLab images'
    broken pin_problems 'msrv = "1.99"' 'msrv = "1.98"' 'clippy.toml msrv: want "1.99", got "1.98"'
    broken pin_problems '| 1.99 (floor)' '| 1.98 (floor)' 'MSRV table row: want'
    broken pin_problems $'edition = "2024"\nmax_width' $'edition = "2021"\nmax_width' '.rustfmt.toml edition: want'
    broken pin_problems 'cargo_deny_version := "0.22.3"' 'cargo_deny_version := "0.22.4"' 'cargo-deny table row: want'
    broken pin_problems 'cargo_deny_version := "0.22.3"' '' 'cargo-deny table row: want ""'
}

test_fixture_hooks() {
    have_tools || return 0
    local guard=$'skip:\n        - run: "! command -v cargo >/dev/null 2>&1"\n      '
    broken hook_problems 'run: just fmt-rs {' "${guard}run: just fmt-rs {" 'hook: +pre-commit.rustfmt {"glob":"*.rs","skip"'
    broken hook_problems 'run: just test' "${guard}run: just test" 'hook: +pre-push.tests {"glob":"*","skip"'
    broken hook_problems 'run: just lint-rs' $'only: [{ref: main}]\n      run: just lint-rs' 'hook: +pre-commit.clippy'
    broken hook_problems $'      skip:\n        - run: "! command -v cargo-deny >/dev/null 2>&1"\n' '' 'hook: -pre-push.cargo-deny'
    broken hook_problems '"*Cargo.toml"' '"**/Cargo.toml"' 'hook: -pre-commit.clippy'
    broken hook_problems $'        - "deny.toml"\n' '' 'hook: -pre-push.cargo-deny'
    broken hook_problems $'      stage_fixed: true\n' '' 'hook: -pre-commit.rustfmt'
    broken hook_problems $'run: just lint-rs\n\n    cargo-deny:' $'run: just other\n\n    cargo-deny:' 'hook: -pre-push.clippy'
    broken hook_problems $'pre-push:\n  commands:' $'pre-push:\n  skip: true\n  commands:' 'hook: -pre-push keys: commands'
}

test_fixture_ci() {
    have_tools || return 0
    broken ci_problems '    - run: just deny-rs' '    - run: echo skipped' 'GitHub: -rust-security: just deny-rs'
    broken ci_problems $'    - just lint-rs\n' '' 'GitLab: -rust-lint: just lint-rs'
    broken ci_problems '  stage: security' $'  stage: security\n  allow_failure: true' 'GitLab has an unexpected key: allow_failure'
    broken ci_problems '  stage: security' $'  stage: security\n  when: manual' 'GitLab has an unexpected key: when'
    broken ci_problems '  stage: security' $'  stage: security\n  before_script: [exit 0]' 'GitLab has an unexpected key: before_script'
    broken ci_problems '  stage: security' $'  stage: security\n  inherit: {default: false}' 'GitLab has an unexpected key: inherit'
    broken ci_problems '  stage: security' $'  stage: security\n  rules: []' 'GitLab has an unexpected key: rules'
    broken ci_problems $'rust-security:\n' $'rust-security:\n  if: false\n' 'GitHub has an unexpected key: if'
    broken ci_problems '    - run: just test' $'    - run: just test\n      continue-on-error: true' 'GitHub has an unexpected key: continue-on-error'
    broken ci_problems $'rust-lint:\n  stage: lint' $'x: oops\nrust-lint:\n  allow_failure: true\n  stage: lint' 'GitLab has an entry that is not a job'
    broken ci_problems 'actions/checkout@<40-char-sha>' 'actions/checkout@main' 'GitHub: +rust-lint: uses actions/checkout@main'
    broken ci_problems '    - run: just test' $'    - uses: some/action@main\n    - run: just test' 'GitHub: +rust-test: uses some/action@main'
    broken ci_problems $'    - uses: actions/checkout@<40-char-sha> # vX.Y.Z\n    - run: bash bin/install-tools.sh' \
        $'    - run: bash bin/install-tools.sh\n    - uses: actions/checkout@<40-char-sha> # vX.Y.Z' 'GitHub: -rust-lint'
    broken ci_problems 'runs-on: ubuntu-24.04' 'runs-on: ubuntu-latest' 'GitHub: +rust-lint on ubuntu-latest'
    broken ci_problems '  stage: security' '  stage: test' 'GitLab: +rust-security stage test'
    broken ci_problems '    - run: just test' '    - run: just test || true' 'GitHub: +rust-test: just test || true'
    broken ci_problems '    - just deny-rs' '    - command -v cargo-deny && just deny-rs' 'GitLab: -rust-security: just deny-rs'
    broken ci_problems '"cargo-deny@$deny_version"' 'cargo-deny' 'GitHub: +rust-security: cargo install --locked cargo-deny'
}

test_fixture_config() {
    have_tools || return 0
    broken config_problems 'unsafe_code = "forbid"' 'unsafe_code = "warn"' 'config: -Cargo.toml lints'
    broken config_problems $'nursery = "warn"\n' '' 'config: -Cargo.toml lints'
    broken config_problems 'profile = "minimal"' 'profile = "default"' 'config: -rust-toolchain.toml'
    broken config_problems 'resolver = "3"' 'resolver = "2"' 'config: -Cargo.toml workspace'
    broken config_problems $'msrv = "1.99"\n' $'msrv = "1.99"\ntoo-many-arguments-threshold = 100\n' 'config: -clippy.toml'
    broken config_problems 'max_width = 100' 'max_width = 80' 'config: -.rustfmt.toml'
    broken config_problems 'yanked = "deny"' 'yanked = "warn"' 'config: -deny.toml advisories'
    broken config_problems 'unknown-git = "deny"' 'unknown-git = "allow"' 'config: -deny.toml sources'
}

test_fixture_member() {
    have_tools || return 0
    broken member_problems $'[lints]\nworkspace = true' '' 'member lints.workspace: want'
    broken member_problems 'edition.workspace = true' '' 'member package.edition.workspace: want'
    broken member_problems 'rust-version.workspace = true' '' 'member package.rust-version.workspace: want'
}

test_fixture_recipes() {
    have_tools || return 0
    broken recipe_problems '|| rustfmt -- "$@"' '|| rustfmt -- $@' 'fmt-rs with one file: want'
    broken recipe_problems '[ "$#" -eq 0 ] || rustfmt -- "$@"' 'rustfmt -- "$@"' 'fmt-rs with no Rust files ran rustfmt'
    broken recipe_problems 'rustfmt --check -- "$@"' 'rustfmt -- "$@"' 'fmt-rs-check with no arguments: want'
    broken recipe_problems '[ "$#" -eq 0 ] || rustfmt --check' 'rustfmt --check' 'fmt-rs-check with no Rust files ran rustfmt'
    broken recipe_problems $'cd "$ROOT"\n' '' 'got "outside the repo root: cargo[test]'
    broken recipe_problems 'cargo clippy' 'rustfmt clippy' 'lint-rs: want'
    broken recipe_problems 'rustfmt --check -- "$@"' 'cargo --check -- "$@"' 'fmt-rs-check with no arguments: want'
    # The first match is in fmt-rs; `\n    ` and four spaces reach fmt-rs-check's.
    local at flag indent
    for at in 'fmt-rs|        ' $'fmt-rs-check|\n    '; do
        broken recipe_problems "${at#*|}git ls-files -z '*.rs' >\"\$list\"" "${at#*|}git ls-files -z '*.rs' >\"\$list\" || true" "${at%%|*} passes when git fails"
        # Newline-separated on both sides, so every file is read but git quotes
        # é and q"x.
        flag="" indent="        "
        [ "${at%%|*}" = fmt-rs ] || flag="[--check]" indent="    "
        broken recipe_problems "${at#*|}git ls-files -z '*.rs' >\"\$list\""$'\n'"${indent}while IFS= read -r -d ''" \
            "${at#*|}git ls-files '*.rs' >\"\$list\""$'\n'"${indent}while IFS= read -r" \
            "got \"rustfmt${flag}[--][a b.rs][link.rs][src/lib.rs]\""
        broken recipe_problems "${at#*|}while IFS= read -r -d '' f; do if [ -e \"\$f\" ] || [ -L \"\$f\" ]" "${at#*|}while IFS= read -r -d '' f; do if [ -n \"\$f\" ]" "${at%%|*} with no arguments: want"
        broken recipe_problems "${at#*|}while IFS= read -r -d '' f; do if [ -e \"\$f\" ] || [ -L \"\$f\" ]" "${at#*|}while IFS= read -r -d '' f; do if [ -e \"\$f\" ]" "${at%%|*} with no arguments: want"
        broken recipe_problems "${at#*|}trap 'rm -f \"\$list\"' EXIT" "${at#*|}:" 'a recipe leaves a temporary file'
    done
    broken recipe_problems '-- -D warnings' '-- -D warnings || true' 'lint-rs passes when its tool fails'
    broken recipe_problems '    cargo deny --locked' '    -cargo deny --locked' 'deny-rs passes when its tool fails'
    broken recipe_problems 'rustfmt --check -- "$@"' 'rustfmt --check -- "$@" || true' 'fmt-rs-check passes when its tool fails'
    broken recipe_problems '|| rustfmt -- "$@"' '|| rustfmt -- "$@" || true' 'fmt-rs passes when its tool fails'
    broken recipe_problems 'cargo test --workspace --locked "$@"' 'cargo test --workspace --locked "$@" || true' 'test passes when its tool fails'
    broken recipe_problems ' -- -D warnings' '' 'lint-rs: want'
    broken recipe_problems 'cargo deny --locked check' 'cargo deny check' 'deny-rs: want'
    broken recipe_problems 'cargo test --workspace --locked "$@"' 'cargo test --workspace --locked' 'tests/run.sh with an argument: want'
    broken recipe_problems 'cargo test --workspace --locked "$@"' 'cargo test "$@"' 'tests/run.sh: want'
    broken recipe_problems "git ls-files -z '*.rs'" "git ls-files -z 'src/*.rs'" 'fmt-rs with no arguments: want'
}

test_fixture_parse() {
    have_tools || return 0
    broken parse_problems 'yanked = "deny"' 'yanked = "deny' 'deny.toml does not parse'
    broken parse_problems '`deny.toml` — required.' '' 'deny.toml has no block'
    broken parse_problems 'cd "$ROOT"' 'if cd "$ROOT"' 'tests/run.sh does not parse'
}

test_fixture_layering() {
    have_tools || return 0
    broken layering_problems 'run: just lint-rs' 'run: cargo clippy' 'does not call just: cargo clippy'
    broken layering_problems "git ls-files -z '*.rs'" "git ls-files -z 'src/*.rs'" "!= recipe 'fmt-rs'"
    broken layering_problems 'lint-rs:' 'lint-rust:' "calls recipe 'lint-rs', which the justfile does not define"
}

run_test test_slice_pins "Versions agree across the table, config blocks, recipes and images"
run_test test_slice_hooks "The toolchain's hooks are unguarded and cargo-deny's is guarded"
run_test test_slice_ci "GitHub and GitLab jobs run every recipe, unguarded"
run_test test_slice_layering "The hooks and recipes pass the hook-just gate"
run_test test_slice_config "The lint levels, rustfmt settings and cargo-deny policy are as expected"
run_test test_slice_member "Member crates inherit the workspace's lints, edition and MSRV"
run_test test_slice_recipes "The recipes call rustfmt and cargo with the right arguments"
run_test test_slice_blocks_parse "The config blocks parse"
run_test test_fixture_pins "Fixture: each version mismatch is reported"
run_test test_fixture_hooks "Fixture: a wrong guard, glob or missing hook is reported"
run_test test_fixture_ci "Fixture: a missing or skippable CI check is reported"
run_test test_fixture_config "Fixture: a weakened policy value is reported"
run_test test_fixture_member "Fixture: a member crate that inherits nothing is reported"
run_test test_fixture_recipes "Fixture: a recipe with the wrong arguments is reported"
run_test test_fixture_parse "Fixture: a missing or malformed block is reported"
run_test test_fixture_layering "Fixture: a hook that bypasses just is reported"

generate_report

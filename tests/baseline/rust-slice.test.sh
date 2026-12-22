#!/usr/bin/env bash
# Gate: baseline/languages/rust.md agrees with itself (#684).
#
# The Rust slice has no templates to be compared with, so nothing else would
# notice one of its copies of a version drifting. This checks that:
#
#   - the toolchain, MSRV, edition and cargo-deny versions agree everywhere the
#     slice writes them;
#   - no cargo, clippy or rustfmt hook has a skip guard, cargo-deny's hook has
#     exactly the standard one, each stage runs its recipes, and the globs reach
#     every file that can change the result;
#   - each member crate opts in to the workspace's lints, edition and MSRV;
#   - the formatting recipes pass rustfmt the right files;
#   - both CI platforms call every recipe, with nothing allowed to fail;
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

DENY_GUARD='! command -v cargo-deny >/dev/null 2>&1'
RECIPES="fmt-rs-check lint-rs test deny-rs"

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

# hook_problems <slice-file>
hook_problems() {
    local hooks="$WORKDIR/hooks.yml" name run skip globs want seen=$'\n'
    section_yaml "Hook entries" 0 "$1" >"$hooks"
    while IFS='|' read -r name run skip globs; do
        [ -n "$name" ] || continue
        seen="$seen${name%%.*} $run"$'\n'
        if [ "$run" = "just deny-rs" ]; then
            same "$name guard" "$DENY_GUARD" "$skip"
        elif [ -n "$skip" ]; then
            command printf '%s has a skip guard: %s\n' "$name" "$skip"
        fi
        case "$run" in
            "just lint-rs" | "just deny-rs")
                case " $globs " in
                    *" *Cargo.toml "*) ;;
                    *) command printf '%s glob does not reach every Cargo.toml\n' "$name" ;;
                esac
                ;;
            "just fmt-rs-check")
                case " $globs " in
                    *" .rustfmt.toml "*) ;;
                    *) command printf '%s glob misses .rustfmt.toml\n' "$name" ;;
                esac
                ;;
        esac
    done < <(yq -r '
      to_entries[] | .key as $s | .value.commands | to_entries[]
      | $s + "." + .key + "|" + .value.run
        + "|" + ([(.value.skip // [])] | flatten | map(.run // tostring) | join(" ; "))
        + "|" + ([(.value.glob // [])] | flatten | join(" "))' "$hooks")
    for want in "pre-commit just fmt-rs {staged_files}" "pre-commit just lint-rs" \
        "pre-push just fmt-rs-check" "pre-push just lint-rs" "pre-push just deny-rs" "pre-push just test"; do
        case "$seen" in
            *$'\n'"$want"$'\n'*) ;;
            *) command printf 'missing hook: %s\n' "$want" ;;
        esac
    done
    # `only` skips a hook as surely as `skip` does, and both also work on a stage.
    yq -r 'to_entries[] | select(.value | (has("skip") or has("only"))) | .key + " can be skipped as a whole"' "$hooks"
    yq -r '.[].commands[] | select(has("only")) | "a hook has an only condition: " + .run' "$hooks"
}

# ci_problems <slice-file>
ci_problems() {
    local n platform runs recipe key
    for n in 1 2; do
        platform=GitHub
        [ "$n" -eq 1 ] || platform=GitLab
        section_yaml "CI job" "$n" "$1" >"$WORKDIR/ci.yml"
        runs="$(yq -r '.[] | ((.steps // [])[].run, (.script // [])[]) | select(. != null)' "$WORKDIR/ci.yml")"
        for recipe in $RECIPES; do
            command grep -qFx "just $recipe" <<<"$runs" ||
                command printf '%s never runs just %s\n' "$platform" "$recipe"
        done
        # Any key that makes a job or step conditional or non-blocking.
        yq -r '[.. | select(tag == "!!map") | keys | .[]] | unique | .[]
          | select(test("^(if|when|rules|only|except|allow_failure|continue-on-error)$"))' "$WORKDIR/ci.yml" |
            while IFS= read -r key; do command printf '%s has a skippable check: %s\n' "$platform" "$key"; done
        # In a script, the one accepted `||` is `|| exit 1`.
        command printf '%s\n' "$runs" | command sed 's/|| exit 1$//' |
            { command grep -E '\|\||command -v' || true; } |
            while IFS= read -r key; do command printf '%s has a skippable check: %s\n' "$platform" "$key"; done
    done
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

# fmt_problems <slice-file> — runs both formatting recipes in a scratch repo
# with a rustfmt that only records its arguments.
fmt_problems() {
    local dir="$WORKDIR/fmt" recipe flag got
    command rm -rf "$dir"
    command mkdir -p "$dir/bin" "$dir/repo"
    fence_after_label justfile "$1" >"$dir/recipes"
    { command printf 'set positional-arguments\n\n' && command cat "$dir/recipes"; } >"$dir/repo/justfile"
    command printf '#!/bin/sh\nfor a; do printf "[%%s]" "$a"; done >>"$RUSTFMT_LOG"\n' >"$dir/bin/rustfmt"
    command chmod +x "$dir/bin/rustfmt"
    fmt_git "$dir" init -q
    for recipe in fmt-rs fmt-rs-check; do
        flag=""
        [ "$recipe" = fmt-rs ] || flag="[--check]"
        fmt_git "$dir" rm -rq --cached --ignore-unmatch .
        got="$(fmt_run "$dir" "$recipe")"
        [ -z "$got" ] || command printf '%s with no Rust files ran rustfmt: %s\n' "$recipe" "$got"
        command mkdir -p "$dir/repo/src"
        command touch "$dir/repo/a b.rs" "$dir/repo/src/lib.rs" "$dir/repo/untracked.rs"
        fmt_git "$dir" add "a b.rs" src/lib.rs
        same "$recipe with no arguments" "${flag}[--][a b.rs][src/lib.rs]" "$(fmt_run "$dir" "$recipe")"
    done
    same "fmt-rs with one file" "[--][a b.rs]" "$(fmt_run "$dir" fmt-rs "a b.rs")"
}

fmt_git() { (cd "$1/repo" && shift && env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git "$@"); }

# fmt_run <dir> <recipe> [args] — prints what rustfmt was called with. BASH_ENV
# is unset because a startup file that rebuilds PATH would hide the stub.
fmt_run() {
    local dir="$1"
    shift
    : >"$dir/log"
    (cd "$dir/repo" && env -u BASH_ENV -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE \
        RUSTFMT_LOG="$dir/log" PATH="$dir/bin:$PATH" just "$@" >/dev/null 2>&1) ||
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
        command printf '%s\n' "$out"
}

# --- The real slice ----------------------------------------------------------

test_slice_pins() {
    assert_output_empty "$(pin_problems "$SLICE")" "rust.md's versions agree with each other"
}

test_slice_hooks() {
    have_tools || return 0
    assert_output_empty "$(hook_problems "$SLICE")" "Only cargo-deny's hook is skip-guarded"
}

test_slice_ci() {
    have_tools || return 0
    assert_output_empty "$(ci_problems "$SLICE")" "Both platforms run every recipe unguarded"
}

test_slice_layering() {
    have_tools || return 0
    assert_output_empty "$(layering_problems "$SLICE")" "The hooks and recipes pass hook-just-gate.sh"
}

test_slice_member() {
    have_tools || return 0
    assert_output_empty "$(member_problems "$SLICE")" "Member crates inherit the workspace's settings"
}

test_slice_fmt() {
    have_tools || return 0
    assert_output_empty "$(fmt_problems "$SLICE")" "The formatting recipes pass rustfmt the right files"
}

test_slice_blocks_parse() {
    have_tools || return 0
    local label
    for label in rust-toolchain.toml Cargo.toml 'crates/<name>/Cargo.toml' clippy.toml .rustfmt.toml deny.toml; do
        fence_after_label "$label" "$SLICE" >"$WORKDIR/block.toml"
        assert_true "[ -s \"$WORKDIR/block.toml\" ]" "$label has a non-empty block"
        assert_true "yq -p toml -o json \"$WORKDIR/block.toml\" >/dev/null" "$label parses as TOML"
    done
    fence_after_label tests/run.sh "$SLICE" >"$WORKDIR/run.sh"
    assert_true "[ -s \"$WORKDIR/run.sh\" ]" "tests/run.sh has a non-empty block"
    assert_true "bash -n \"$WORKDIR/run.sh\"" "tests/run.sh parses as bash"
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
    broken hook_problems 'run: just fmt-rs {' "${guard}run: just fmt-rs {" 'pre-commit.rustfmt has a skip guard'
    broken hook_problems 'run: just lint-rs' "${guard}run: just lint-rs" 'pre-commit.clippy has a skip guard'
    broken hook_problems 'run: just test' "${guard}run: just test" 'pre-push.tests has a skip guard'
    broken hook_problems 'run: just lint-rs' $'skip: true\n      run: just lint-rs' 'pre-commit.clippy has a skip guard'
    broken hook_problems $'      skip:\n        - run: "! command -v cargo-deny >/dev/null 2>&1"\n' '' 'pre-push.cargo-deny guard: want'
    broken hook_problems '"*Cargo.toml"' '"**/Cargo.toml"' 'pre-commit.clippy glob does not reach'
    broken hook_problems 'run: just deny-rs' 'run: just lint-rs' 'missing hook: pre-push just deny-rs'
    broken hook_problems $'run: just lint-rs\n\n    cargo-deny:' $'run: just other\n\n    cargo-deny:' 'missing hook: pre-push just lint-rs'
    broken hook_problems '        - ".rustfmt.toml"' '        - "x"' 'pre-push.rustfmt glob misses .rustfmt.toml'
    broken hook_problems 'run: just lint-rs' $'only: [{ref: main}]\n      run: just lint-rs' 'only condition: just lint-rs'
    broken hook_problems $'pre-push:\n  commands:' $'pre-push:\n  skip: true\n  commands:' 'pre-push can be skipped as a whole'
}

test_fixture_ci() {
    have_tools || return 0
    broken ci_problems '    - run: just deny-rs' '    - run: true' 'GitHub never runs just deny-rs'
    broken ci_problems $'    - just lint-rs\n' '' 'GitLab never runs just lint-rs'
    broken ci_problems '  stage: security' $'  stage: security\n  allow_failure: true' 'GitLab has a skippable check: allow_failure'
    broken ci_problems '  stage: security' $'  stage: security\n  when: manual' 'GitLab has a skippable check: when'
    broken ci_problems '  stage: security' $'  stage: security\n  rules: []' 'GitLab has a skippable check: rules'
    broken ci_problems $'rust-security:\n' $'rust-security:\n  if: false\n' 'GitHub has a skippable check: if'
    broken ci_problems '    - run: just test' $'    - run: just test\n      continue-on-error: true' 'GitHub has a skippable check: continue-on-error'
    broken ci_problems '    - run: just test' '    - run: just test || true' 'GitHub has a skippable check: just test || true'
    broken ci_problems '    - just deny-rs' '    - command -v cargo-deny && just deny-rs' 'GitLab has a skippable check: command -v'
}

test_fixture_member() {
    have_tools || return 0
    broken member_problems $'[lints]\nworkspace = true' '' 'member lints.workspace: want'
    broken member_problems 'edition.workspace = true' '' 'member package.edition.workspace: want'
    broken member_problems 'rust-version.workspace = true' '' 'member package.rust-version.workspace: want'
}

test_fixture_fmt() {
    have_tools || return 0
    broken fmt_problems '|| rustfmt -- "$@"' '|| rustfmt -- $@' 'fmt-rs with one file: want'
    broken fmt_problems '[ "$#" -eq 0 ] || rustfmt -- "$@"' 'rustfmt -- "$@"' 'fmt-rs with no Rust files ran rustfmt'
    broken fmt_problems "git ls-files '*.rs'" "git ls-files 'src/*.rs'" 'fmt-rs with no arguments: want'
}

test_fixture_layering() {
    have_tools || return 0
    broken layering_problems 'run: just lint-rs' 'run: cargo clippy' 'does not call just: cargo clippy'
    broken layering_problems "git ls-files '*.rs'" "git ls-files 'src/*.rs'" "!= recipe 'fmt-rs'"
    broken layering_problems 'lint-rs:' 'lint-rust:' "calls recipe 'lint-rs', which the justfile does not define"
}

run_test test_slice_pins "Versions agree across the table, config blocks, recipes and images"
run_test test_slice_hooks "The toolchain's hooks are unguarded and cargo-deny's is guarded"
run_test test_slice_ci "GitHub and GitLab jobs run every recipe, unguarded"
run_test test_slice_layering "The hooks and recipes pass the hook-just gate"
run_test test_slice_member "Member crates inherit the workspace's lints, edition and MSRV"
run_test test_slice_fmt "The formatting recipes pass rustfmt the right files"
run_test test_slice_blocks_parse "The config blocks parse"
run_test test_fixture_pins "Fixture: each version mismatch is reported"
run_test test_fixture_hooks "Fixture: a wrong guard, glob or missing hook is reported"
run_test test_fixture_ci "Fixture: a missing or skippable CI check is reported"
run_test test_fixture_member "Fixture: a member crate that inherits nothing is reported"
run_test test_fixture_fmt "Fixture: a formatting recipe with the wrong files is reported"
run_test test_fixture_layering "Fixture: a hook that bypasses just is reported"

generate_report

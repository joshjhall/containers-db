#!/usr/bin/env bash
# Gate: a file-taking recipe gives its tool the right files (#697).
#
# Renders core, shell and Python, then runs every file-taking recipe in a
# scratch repo whose tools only record their arguments. Each recipe must:
#
#   - run the expected tool with the expected flags, so a checker cannot become
#     a fixer, and fail when that tool fails;
#   - given a file, pass on that file and no other;
#   - given none, pass on every tracked file, also when its name has a space, a
#     quote or a non-ASCII character, and also a dangling symlink, which exists
#     and so is the tool's to report;
#   - leave out a tracked file that was deleted but not staged;
#   - fail, without running its tool, when `git ls-files` fails;
#   - not run its tool when every matching file is gone, because a tool given no
#     files may check the whole directory;
#   - leave no temporary file behind.
#
# lint-conflicts and lint-large-files run no tool and skip a path that does not
# exist, so a mangled name would pass unchecked. They are run for real on a bad
# file with a non-ASCII name.
#
# The Rust, TypeScript, Go and Ruby slices have no templates; each one's
# <lang>-slice.test.sh checks its recipes.
#
# Needs yq (mikefarah v4) and just.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

# shellcheck source=tests/baseline/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"

test_suite "Whole-tree recipes"

WORKDIR="$(command mktemp -d)"
trap 'command rm -rf "$WORKDIR"' EXIT
"$REPO_ROOT/baseline/templates/render.sh" --slices shell,python --ci github --out "$WORKDIR/render" >/dev/null
JUSTFILE="$WORKDIR/render/justfile"

have_tools() {
    local t
    for t in yq just; do
        command -v "$t" >/dev/null 2>&1 || {
            skip_test "$t not installed"
            return 1
        }
    done
}

# file_recipes <justfile> — every recipe that takes a file list.
file_recipes() {
    just --justfile "$1" --dump --dump-format json |
        yq -p json -r '.recipes | to_entries[]
          | select([.value.parameters[] | select(.kind != "singular")] | length > 0) | .key'
}

# recipe_types <recipe> — the file types it selects, or `none` for the two that
# select everything and run no tool.
recipe_types() {
    case "$1" in
        lint-conflicts | lint-large-files) command printf 'none\n' ;;
        fmt-config) command printf 'json yml yaml\n' ;;
        fmt-toml) command printf 'toml\n' ;;
        lint-md) command printf 'md\n' ;;
        lint-actions) command printf 'workflow\n' ;;
        fmt-sh | fmt-sh-check | lint-sh) command printf 'sh\n' ;;
        fmt-py | fmt-py-check | lint-py) command printf 'py\n' ;;
    esac
}

# recipe_command <recipe> — its tool and flags, as the stubs record them.
recipe_command() {
    case "$1" in
        fmt-config) command printf 'dprint[fmt]\n' ;;
        fmt-toml) command printf 'taplo[fmt]\n' ;;
        lint-md) command printf 'rumdl[check]\n' ;;
        lint-actions) command printf 'actionlint\n' ;;
        fmt-sh) command printf 'shfmt[-w][-i][4][-ci]\n' ;;
        fmt-sh-check) command printf 'shfmt[-d][-i][4][-ci]\n' ;;
        lint-sh) command printf 'shellcheck[--severity=warning]\n' ;;
        fmt-py) command printf 'ruff[format]\n' ;;
        fmt-py-check) command printf 'ruff[format][--check]\n' ;;
        lint-py) command printf 'ruff[check]\n' ;;
    esac
}

# names <type> — the tracked files of a type that are still there, one per line.
names() {
    local base
    for base in "a b" link 'q"x' é; do
        case "$1" in
            workflow) command printf '.github/workflows/%s.yml\n.github/workflows/%s.yaml\n' "$base" "$base" ;;
            yml | yaml) command printf '%s.%s\n.github/workflows/%s.%s\n' "$base" "$1" "$base" "$1" ;;
            *) command printf '%s.%s\n' "$base" "$1" ;;
        esac
    done
}

# expected_args <types> — `[file]` for each file, in git's order.
expected_args() {
    local type file
    for type in $1; do names "$type"; done | LC_ALL=C command sort | while IFS= read -r file; do
        command printf '[%s]' "$file"
    done
}

# setup_repo <dir> <justfile> — the scratch repo, the tool stubs and a git that
# prints one name and then fails.
setup_repo() {
    local dir="$1" type file tool
    command mkdir -p "$dir/repo/.github/workflows" "$dir/bin" "$dir/badgit" "$dir/tmp"
    command cp "$2" "$dir/repo/justfile"
    for type in sh py json yml yaml toml md; do
        while IFS= read -r file; do
            case "$file" in
                *link.*) command ln -s nowhere "$dir/repo/$file" ;;
                *) command printf 'x\n' >"$dir/repo/$file" ;;
            esac
        done < <(names "$type")
        command printf 'x\n' >"$dir/repo/gone.$type"
    done
    command touch "$dir/repo/.github/workflows/gone.yml"
    repo_git "$dir" init -q
    repo_git "$dir" add -A
    command rm "$dir/repo"/gone.* "$dir/repo/.github/workflows/gone.yml"
    for tool in shellcheck shfmt ruff dprint taplo rumdl actionlint; do
        command printf '#!/bin/sh\n{ printf %%s "${0##*/}"; for a; do printf "[%%s]" "$a"; done; } >>"$STUB_LOG"\nexit "$STUB_EXIT"\n' >"$dir/bin/$tool"
    done
    command printf '#!/bin/sh\nprintf "a b.sh\\0"\nexit 1\n' >"$dir/badgit/git"
    # Without a template, macOS mktemp ignores TMPDIR, which would hide a leak.
    command printf '#!/bin/sh\nexec "%s" "$TMPDIR/list.XXXXXX"\n' "$(command -v mktemp)" >"$dir/bin/mktemp"
    command chmod +x "$dir/bin"/* "$dir/badgit/git"
}

repo_git() { (cd "$1/repo" && shift && env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git "$@"); }

# run_recipe <dir> <recipe> [file] — sets RC and OUT, and ARGS to the tool and
# its arguments. STUB_EXIT is the stubs' exit code; STUB_PATH goes in front of
# PATH. BASH_ENV is unset because a startup
# file that rebuilds PATH would hide the stubs.
run_recipe() {
    local dir="$1"
    shift
    : >"$dir/log"
    RC=0
    OUT="$(cd "$dir/repo" && env -u BASH_ENV -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE \
        TMPDIR="$dir/tmp" STUB_LOG="$dir/log" STUB_EXIT="${STUB_EXIT:-0}" \
        PATH="${STUB_PATH:-}$dir/bin:$PATH" just "$@" 2>&1)" || RC=$?
    ARGS="$(command cat "$dir/log")"
}

# recipe_problems <name> <justfile> — prints one line per problem.
recipe_problems() {
    local dir="$WORKDIR/$1" recipe recipes types want
    setup_repo "$dir" "$2"
    recipes="$(file_recipes "$2")"
    [ -n "$recipes" ] || command printf 'no file-taking recipes found\n'
    for recipe in $recipes; do
        types="$(recipe_types "$recipe")"
        [ -n "$types" ] || {
            command printf '%s: not in recipe_types; add it there\n' "$recipe"
            continue
        }
        run_recipe "$dir" "$recipe"
        [ "$RC" -eq 0 ] || command printf '%s: failed: %s\n' "$recipe" "$OUT"
        if [ "$types" != none ]; then
            want="$(recipe_command "$recipe")[--]$(expected_args "$types")"
            [ "$ARGS" = "$want" ] ||
                command printf '%s: want %s, got %s\n' "$recipe" "$want" "$ARGS"
            want="$(recipe_command "$recipe")[--][a b.sh]"
            run_recipe "$dir" "$recipe" "a b.sh"
            [ "$ARGS" = "$want" ] ||
                command printf '%s: with one file, want %s, got %s\n' "$recipe" "$want" "$ARGS"
            STUB_EXIT=1 run_recipe "$dir" "$recipe"
            [ "$RC" -ne 0 ] || command printf '%s: passes when its tool fails\n' "$recipe"
        fi
        STUB_PATH="$dir/badgit:" run_recipe "$dir" "$recipe"
        [ "$RC" -ne 0 ] || command printf '%s: passes when git fails\n' "$recipe"
        [ -z "$ARGS" ] || command printf '%s: runs its tool when git fails\n' "$recipe"
        [ -z "$(command ls -A "$dir/tmp")" ] || {
            command printf '%s: leaves a temporary file\n' "$recipe"
            command rm -rf "${dir:?}/tmp"
            command mkdir "$dir/tmp"
        }
    done
    # The two recipes without a tool, on files they must report.
    command printf '<<<<<<< HEAD\n' >"$dir/repo/é.md"
    run_recipe "$dir" lint-conflicts
    [ "$RC" -eq 1 ] && [[ "$OUT" == *é.md* ]] || command printf 'lint-conflicts: misses a marker in é.md\n'
    command head -c 1048577 /dev/zero >"$dir/repo/é.md"
    run_recipe "$dir" lint-large-files
    [ "$RC" -eq 1 ] && [[ "$OUT" == *"é.md is over 1 MB"* ]] ||
        command printf 'lint-large-files: misses é.md over 1 MB\n'
    # Every file gone but still tracked: nothing is left to check.
    command rm -rf "$dir/repo"/*.* "$dir/repo/.github"
    for recipe in $recipes; do
        run_recipe "$dir" "$recipe"
        [ "$RC" -eq 0 ] || command printf '%s: fails with no files: %s\n' "$recipe" "$OUT"
        [ -z "$ARGS" ] || command printf '%s: runs its tool with no files\n' "$recipe"
    done
}

test_recipes() {
    have_tools || return 0
    assert_output_empty "$(recipe_problems clean "$JUSTFILE")" "Every file-taking recipe checks the right files"
}

# --- Fixtures: every check must fire -----------------------------------------

# broken <name> <old> <new> <problem> <recipe>... — replaces every <old> in a
# copy of the justfile, then asserts each recipe reports <problem>. Leaves the
# report in PROBLEMS.
broken() {
    local text recipe copy="$WORKDIR/$1.just" old="$2" new="$3" problem="$4" name="$1"
    shift 4
    text="$(command cat "$JUSTFILE")"$'\n'
    [[ "$text" == *"$old"* ]] || {
        _fail "fixture target not found in the justfile: $old"
        return 0
    }
    command printf '%s' "${text//"$old"/"$new"}" >"$copy"
    PROBLEMS="$(recipe_problems "$name" "$copy")"
    for recipe in "$@"; do
        assert_contains "$PROBLEMS" "$recipe: $problem" "$name: $recipe reports: $problem"
    done
}

TOOL_RECIPES=(fmt-config fmt-toml lint-md lint-actions fmt-sh fmt-sh-check lint-sh fmt-py fmt-py-check lint-py)

test_fixture_quoted_names() {
    have_tools || return 0
    # Newline-separated names on both sides, so every file is read but git
    # quotes é and q"x. Changing only one side would read no names at all. Each
    # recipe must lose those files and nothing else.
    local recipe tool want got text JUSTFILE="$JUSTFILE"
    text="$(command cat "$JUSTFILE")"
    command printf '%s\n' "${text//"read -r -d ''"/read -r}" >"$WORKDIR/newline.just"
    JUSTFILE="$WORKDIR/newline.just"
    broken quoted 'git ls-files -z' 'git ls-files' 'misses' lint-conflicts lint-large-files
    for recipe in "${TOOL_RECIPES[@]}"; do
        want="$(expected_args "$(recipe_types "$recipe")")"
        got="$(command printf '%s\n' "$want" | command sed -e 's/\[[^]]*é[^]]*\]//g' -e 's/\[[^]]*"[^]]*\]//g')"
        tool="$(recipe_command "$recipe")[--]"
        assert_contains "$PROBLEMS"$'\n' "$recipe: want $tool$want, got $tool$got"$'\n' "quoted: $recipe is given only $got"
    done
}

test_fixture_missing_and_links() {
    have_tools || return 0
    broken deleted 'if [ -e "$f" ] || [ -L "$f" ]; then' 'if [ -n "$f" ]; then' 'want' "${TOOL_RECIPES[@]}"
    broken links ' || [ -L "$f" ]' '' 'want' "${TOOL_RECIPES[@]}"
}

test_fixture_no_files() {
    have_tools || return 0
    broken nofiles '[ "$#" -eq 0 ] || ' '' 'runs its tool with no files' "${TOOL_RECIPES[@]}"
    broken emptyfails '[ "$#" -eq 0 ] || ' '[ "$#" -ne 0 ] && ' 'fails with no files' "${TOOL_RECIPES[@]}"
}

test_fixture_wrong_command() {
    have_tools || return 0
    broken ignoresfiles 'if [ "$#" -eq 0 ]; then' 'set --; if true; then' 'with one file, want' "${TOOL_RECIPES[@]}"
    broken shwrites 'shfmt -d' 'shfmt -w' 'want' fmt-sh-check
    broken pywrites 'ruff format --check' 'ruff format' 'want' fmt-py-check
}

test_fixture_failing_and_unknown_recipes() {
    have_tools || return 0
    broken toolfails $' -- "$@"\n' $' -- "$@"; exit 1\n' 'failed: ' "${TOOL_RECIPES[@]}"
    broken swallowed $' -- "$@"\n' $' -- "$@" || true\n' 'passes when its tool fails' "${TOOL_RECIPES[@]}"
    broken unknown 'lint-md *files' 'lint-prose *files' 'not in recipe_types' lint-prose
}

test_fixture_git_failure_and_cleanup() {
    have_tools || return 0
    broken gitfail '>"$list"' '>"$list" || true' 'passes when git fails' \
        lint-conflicts lint-large-files "${TOOL_RECIPES[@]}"
    local recipe
    for recipe in "${TOOL_RECIPES[@]}"; do
        assert_contains "$PROBLEMS" "$recipe: runs its tool when git fails" "gitfail: $recipe runs its tool"
    done
    broken leak "trap 'rm -f \"\$list\"' EXIT" ':' 'leaves a temporary file' \
        lint-conflicts lint-large-files "${TOOL_RECIPES[@]}"
}

run_test test_recipes "Deleted, non-ASCII and dangling names, and a failing git"
run_test test_fixture_quoted_names "Fixture: a mangled name is reported"
run_test test_fixture_missing_and_links "Fixture: a deleted file or a skipped symlink is reported"
run_test test_fixture_no_files "Fixture: a tool run without files is reported"
run_test test_fixture_wrong_command "Fixture: wrong flags or an ignored file list is reported"
run_test test_fixture_failing_and_unknown_recipes "Fixture: a failing or unlisted recipe is reported"
run_test test_fixture_git_failure_and_cleanup "Fixture: an ignored git failure or a leftover file is reported"

generate_report

# shellcheck shell=bash
# Scaffolding shared by the <lang>-slice.test.sh gates: the tool check, the
# recipe runner, the layering check and the fixture helper. Source it after
# harness.sh and slice-parsers.sh; it runs nothing.
#
# The sourcing gate must set:
#   SCRIPT_DIR  tests/baseline
#   SLICE       the slice file it checks
#   WORKDIR     a scratch directory it cleans up, with a rendered repo in
#               WORKDIR/render
# A gate that needs more than yq and just sets EXTRA_TOOLS after sourcing this.

EXTRA_TOOLS=""

# have_tools — skips the test and fails when a tool the gate needs is missing.
have_tools() {
    local t
    for t in yq just $EXTRA_TOOLS; do
        command -v "$t" >/dev/null 2>&1 || {
            skip_test "$t not installed"
            return 1
        }
    done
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

# repo_git <dir> [args] — git in <dir>/repo, whatever repo the caller is in.
repo_git() { (cd "$1/repo" && shift && env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git "$@"); }

# recipe_run <dir> <recipe> [args] — prints the arguments the stub was given,
# after `just <recipe> failed` if it did. Its stderr is left in <dir>/stderr.
# STUB_EXIT is the stub's exit code; STUB_PATH goes in front of PATH. `test`
# starts run.sh from /, and the stub says so when it is not called in the repo
# root.
# BASH_ENV is unset because a startup file that rebuilds PATH would hide it, and
# GOTOOLCHAIN so that only the slice's own justfile can set it.
recipe_run() {
    local dir="$1"
    shift
    : >"$dir/log"
    (cd "$dir/repo" && env -u BASH_ENV -u GOTOOLCHAIN -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE \
        TMPDIR="$dir/tmp" STUB_ROOT="$dir/repo" STUB_LOG="$dir/log" STUB_EXIT="${STUB_EXIT:-0}" PATH="${STUB_PATH:-}$dir/bin:$PATH" just "$@" >/dev/null 2>"$dir/stderr") ||
        command printf 'just %s failed' "$*"
    command cat "$dir/log"
}

# broken <check> <old> <new> <expected problem>
# Replaces the first <old> in a scratch copy of the slice and asserts <check>
# reports <expected problem>. A replacement that changes nothing is a test bug.
broken() {
    local text copy="$WORKDIR/broken.md"
    text="$(command cat "$SLICE")"
    case "$text" in
        *"$2"*) ;;
        *)
            _fail "fixture target not found in ${SLICE##*/}: $2"
            return 0
            ;;
    esac
    command printf '%s\n' "${text%%"$2"*}$3${text#*"$2"}" >"$copy"
    assert_contains "$("$1" "$copy")" "$4" "$1 reports: $4"
}

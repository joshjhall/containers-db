# shellcheck shell=bash
# Fence, table and pin parsers for the language slices, shared by
# validate-slices.sh and the <lang>-slice.test.sh gates. Source it; it runs
# nothing.
#
# The sourcing script must set WORKDIR to a scratch directory it cleans up:
# the fence readers buffer a block there until its closing fence is seen.

# Fenced-code tracking, shared by every parser in this file so they cannot
# disagree on what a fence is. CommonMark's rules, the subset the slices use:
# a fence opens on a run of 3+ backticks or 3+ tildes; it closes only on a run
# of the SAME character at least as long, followed by nothing but whitespace.
# So inside a ``` fence, "```bash", "``` bash" and "~~~" are all content.

# fence_run <line>
# Sets FENCE_RUN to the line's leading run of 3+ backticks or tildes and
# FENCE_REST to what follows it; FENCE_RUN is empty when the line opens no
# fence. Pure parameter expansion: no subshell per line.
fence_run() {
    local line="$1" ch rest
    FENCE_RUN="" FENCE_REST=""
    case "$line" in
        '```'*) ch='`' ;;
        '~~~'*) ch='~' ;;
        *) return 0 ;;
    esac
    rest="$line"
    while [ "${rest#"$ch"}" != "$rest" ]; do
        FENCE_RUN="$FENCE_RUN$ch"
        rest="${rest#"$ch"}"
    done
    FENCE_REST="$rest"
}

# fence_closes <open-run> <line>
# Succeeds when <line> closes a fence opened by <open-run>.
fence_closes() {
    fence_run "$2"
    [ -n "$FENCE_RUN" ] || return 1
    [ "${FENCE_RUN%"${FENCE_RUN#?}"}" = "${1%"${1#?}"}" ] || return 1
    [ "${#FENCE_RUN}" -ge "${#1}" ] || return 1
    case "$FENCE_REST" in
        *[![:space:]]*) return 1 ;;
    esac
    return 0
}

# rc_settings <file>
# Prints the settings lines of an rc-style file: every line that is neither
# blank nor a `#` comment, with surrounding whitespace trimmed.
rc_settings() {
    local line
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        case "$line" in
            '' | '#'*) continue ;;
        esac
        command printf '%s\n' "$line"
    done <"$1"
}

# slice_fence_block <lang> <slice-file>
# Prints, verbatim, the FIRST ```<lang> fence under the slice's
# `## Config files` heading — the slice's literal copy of a file it ships.
# Prints nothing when the heading or the fence is absent or the fence is
# unterminated, which the caller treats as a failure, never as a match.
slice_fence_block() {
    # Fences go through fence_run/fence_closes, so a `## ` line inside any
    # fence is example content, never a heading. `capture` is set only on a
    # <lang> opener inside the section, and its close is the only successful
    # return.
    local lang="$1" line in_section=0 fence="" capture=0 block="$WORKDIR/fence.$$"
    shift
    : >"$block"
    while IFS= read -r line || [ -n "$line" ]; do
        if [ -n "$fence" ]; then
            if fence_closes "$fence" "$line"; then
                if [ "$capture" -eq 1 ]; then
                    command cat "$block"
                    command rm -f "$block"
                    return 0
                fi
                fence=""
            elif [ "$capture" -eq 1 ]; then
                command printf '%s\n' "$line" >>"$block"
            fi
            continue
        fi
        fence_run "$line"
        if [ -n "$FENCE_RUN" ]; then
            fence="$FENCE_RUN"
            case "$FENCE_REST" in
                "$lang" | "$lang "*) [ "$in_section" -eq 1 ] && capture=1 ;;
            esac
            continue
        fi
        case "$line" in
            '## Config files' | '## Config files '*) in_section=1 ;;
            '## '*) in_section=0 ;;
        esac
    done <"$1"
    command rm -f "$block"
}

# slice_fence_settings <lang> <slice-file>
# The settings lines (as rc_settings) of slice_fence_block's block — the form a
# config copy is compared in (`ini` for shell's .shellcheckrc, `toml` for
# python's ruff.toml). TOML table headers like `[lint]` are kept, so a setting
# moved between tables is drift. Empty whenever slice_fence_block is.
slice_fence_settings() {
    local raw="$WORKDIR/settings.$$"
    slice_fence_block "$@" >"$raw"
    rc_settings "$raw"
    command rm -f "$raw"
}

# required_pin <file>
# Prints the bare version from a top-level `required-version = "==X.Y.Z"` line
# (ruff.toml, uv.toml), or nothing when there is none.
required_pin() {
    local line
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            'required-version = "=='*'"')
                line="${line#*==}"
                command printf '%s\n' "${line%\"}"
                return 0
                ;;
        esac
    done <"$1"
}

# slice_ci_images <slice-file>
# Prints `<job> <image>` for each GitLab job in the slice: a column-0 `name:`
# line names the job, and its `  image:` line (comment stripped) names the image.
slice_ci_images() {
    local line job="" img
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            [a-z]*:) job="${line%:}" ;;
            '  image: '*)
                img="${line#  image: }"
                img="${img%% *}"
                command printf '%s %s\n' "$job" "$img"
                ;;
        esac
    done <"$1"
}

# fence_after_label <label> <slice-file>
# Prints, verbatim, the first fence that follows the line naming <label> as a
# backticked path (e.g. `uv.toml` — required.) — the block the slice says IS
# that file. Empty when the label or its fence is absent or unterminated.
fence_after_label() {
    # Every fence is tracked (fence_run/fence_closes, as slice_fence_block
    # does), so a label-shaped line INSIDE an earlier fence is content and can
    # never arm; only a fence opened while armed is captured.
    local label="$1" line armed=0 fence="" capture=0 block="$WORKDIR/label.$$"
    : >"$block"
    while IFS= read -r line || [ -n "$line" ]; do
        if [ -n "$fence" ]; then
            if fence_closes "$fence" "$line"; then
                if [ "$capture" -eq 1 ]; then
                    command cat "$block"
                    command rm -f "$block"
                    return 0
                fi
                fence=""
            elif [ "$capture" -eq 1 ]; then
                command printf '%s\n' "$line" >>"$block"
            fi
            continue
        fi
        fence_run "$line"
        if [ -n "$FENCE_RUN" ]; then
            fence="$FENCE_RUN"
            [ "$armed" -eq 1 ] && capture=1
            continue
        fi
        case "$line" in
            '`'"$label"'` '*) armed=1 ;;
        esac
    done <"$2"
    command rm -f "$block"
}

# table_pin <tool> <slice-file>
# Prints the `Pinned version` cell of <tool>'s row in the Tools & versions table
# (the third column), trimmed.
table_pin() {
    local line cell
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            "| $1 "*)
                cell="${line#|*|*|}"
                cell="${cell%%|*}"
                cell="${cell#"${cell%%[![:space:]]*}"}"
                command printf '%s\n' "${cell%"${cell##*[![:space:]]}"}"
                return 0
                ;;
        esac
    done <"$2"
}

# selector_problems <slice-file>
# Prints one problem line unless the slice's `## Test framework & runner`
# section has a paragraph that opens `**Selector.**` with text after it on the
# same line (slice-contract.md; the rule is in test-tiers.md). Only a line that
# starts a paragraph counts: a marker inside a fence is example content, and one
# mid-paragraph is a passing mention.
selector_problems() {
    local line in_section=0 fence="" para_start=1 empty=0 rest
    while IFS= read -r line || [ -n "$line" ]; do
        if [ -n "$fence" ]; then
            fence_closes "$fence" "$line" && fence=""
            continue
        fi
        fence_run "$line"
        if [ -n "$FENCE_RUN" ]; then
            fence="$FENCE_RUN"
            para_start=1
            continue
        fi
        case "$line" in
            '## Test framework & runner' | '## Test framework & runner '*) in_section=1 para_start=1 ;;
            '## '*) in_section=0 para_start=1 ;;
            '### '* | '#### '* | '##### '* | '###### '*) para_start=1 ;;
            '**Selector.**'*)
                if [ "$in_section" -eq 1 ] && [ "$para_start" -eq 1 ]; then
                    rest="${line#'**Selector.**'}"
                    case "$rest" in
                        *[![:space:]]*) return 0 ;;
                    esac
                    empty=1
                fi
                para_start=0
                ;;
            *[![:space:]]*) para_start=0 ;;
            *) para_start=1 ;;
        esac
    done <"$1"
    if [ "$empty" -eq 1 ]; then
        command printf 'empty selector: no text after **Selector.** on its line\n'
    else
        command printf 'missing selector: no **Selector.** paragraph under ## Test framework & runner\n'
    fi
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

# --- Shared by the *-slice.test.sh gates --------------------------------------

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
# The caller sources harness.sh and sets SLICE.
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

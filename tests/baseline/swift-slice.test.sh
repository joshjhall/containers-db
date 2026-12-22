#!/usr/bin/env bash
# Gate: baseline/languages/swift.md agrees with itself (#686).
#
# The Swift slice has no templates to be compared with, so nothing else would
# notice one of its copies of a version drifting. This checks that:
#
#   - the Swift, SwiftLint and osv-scanner versions agree everywhere the slice
#     writes them, and the slice is still marked provisional while its Open
#     decisions say it needs validating;
#   - .swift-format, .swiftlint.yml, the Dependabot entry and Package.swift's
#     warnings-as-errors loop are the expected ones;
#   - the hooks are exactly the expected ones, so the formatter and the tests
#     gain no skip guard and no glob loses a file that changes the result;
#   - the recipes and tests/run.sh call the tools with the right arguments, stop
#     on a Swift that is not the pin, and install nothing that fails its hash;
#   - the test selector's command picks the test targets that depend on a path;
#   - both CI platforms run exactly the expected commands, with nothing allowed
#     to fail or be skipped;
#   - the hooks and recipes pass hook-just-gate.sh when added to a rendered
#     justfile.
#
# Each check is a function that prints one line per problem. The fixtures break
# a scratch copy of the slice in one place and assert that the problem is named.
#
# Needs yq (mikefarah v4), jq and just. It does not run Swift.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SLICE="$REPO_ROOT/baseline/languages/swift.md"

# shellcheck source=tests/baseline/lib/harness.sh
source "$SCRIPT_DIR/lib/harness.sh"
# shellcheck source=tests/baseline/lib/slice-parsers.sh
source "$SCRIPT_DIR/lib/slice-parsers.sh"

test_suite "Swift slice self-consistency"

WORKDIR="$(command mktemp -d)"
trap 'command rm -rf "$WORKDIR"' EXIT
"$REPO_ROOT/baseline/templates/render.sh" --slices shell --ci github --out "$WORKDIR/render" >/dev/null

have_tools() {
    local t
    for t in yq jq just; do
        command -v "$t" >/dev/null 2>&1 || {
            skip_test "$t not installed"
            return 1
        }
    done
}

# lint_pin <slice-file> — swiftlint_version in the .swiftlint.yml block.
lint_pin() { fence_after_label .swiftlint.yml "$1" | command sed -n 's/^swiftlint_version: //p'; }

# osv_pin <slice-file> — osv_scanner_version in the justfile block.
osv_pin() { fence_after_label justfile "$1" | command sed -n 's/^osv_scanner_version := "\(.*\)"$/\1/p'; }

pin_problems() {
    local slice="$1" swift tool version floor job image images
    swift="$(fence_after_label .swift-version "$slice")"
    [[ "$swift" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
        command printf '.swift-version is not an exact version: "%s"\n' "$swift"
    same "swift table row" "$swift" "$(table_pin swift "$slice")"
    same "swift-format table row" "$swift" "$(table_pin swift-format "$slice")"

    # The macOS decision names the Xcode that has the pinned Swift.
    same "Swift in the macOS decision" "$swift" "$(command sed -n 's/.*[^0-9.]\([0-9.]*\) comes with Xcode .*/\1/p' "$slice")"

    # SwiftPM reads the version only from the first line.
    floor="$(fence_after_label Package.swift "$slice" | command sed -n '1s|^// swift-tools-version: ||p')"
    same "oldest Swift table row" "$floor (floor)" "$(table_pin "oldest Swift" "$slice")"
    [ "$(command printf '%s\n' 6.2 "$floor" "$swift" | command sort -V | command paste -sd ' ' -)" = "6.2 $floor $swift" ] ||
        command printf 'tools version "%s" is not between 6.2 and %s\n' "$floor" "$swift"

    for tool in "swiftlint:$(lint_pin "$slice")" "osv-scanner:$(osv_pin "$slice")"; do
        version="${tool#*:}"
        [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
            command printf '%s pin is not an exact version: "%s"\n' "${tool%%:*}" "$version"
        same "${tool%%:*} table row" "$version" "$(table_pin "${tool%%:*}" "$slice")"
    done

    images="$(slice_ci_images "$slice")
$(section_yaml "CI job" 1 "$slice" | command awk '/^[a-z].*:$/ { j = $1 } $1 == "container:" { print j, $2 }')"
    same "jobs with a Swift image" "swift-lint swift-test swift-security swift-lint: swift-test: swift-security:" \
        "$(command awk '{ print $1 }' <<<"$images" | command paste -sd ' ' -)"
    while read -r job image; do
        same "${job%:} image" "swift:$swift-trixie" "$image"
    done <<<"$images"
}

provisional_problems() {
    command grep -q '^\*\*Provisional\.\*\*' "$1" || command printf 'no **Provisional.** paragraph\n'
    command grep -q '^- \*\*Validation on a real project\.\*\*' "$1" ||
        command printf 'Open decisions does not list validation on a real project\n'
}

config_problems() {
    differs .swift-format '{"version":1,"indentation":{"spaces":4},"lineLength":100}' \
        "$(fence_after_label .swift-format "$1" | jq -c .)"
    local want
    want="$(
        command cat <<'EOF'
strict true
excluded [".build"]
only_rules ["blanket_disable_command","block_based_kvo","class_delegate_protocol","deployment_target","discarded_notification_center_observer","discouraged_direct_init","duplicate_conditions","duplicate_enum_cases","duplicated_key_in_dictionary_literal","dynamic_inline","force_cast","force_try","identical_operands","invalid_swiftlint_command","invisible_character","legacy_hashing","legacy_random","non_optional_string_data_conversion","notification_center_detachment","ns_number_init_as_function_reference","nsobject_prefer_isequal","overridden_super_call","private_unit_test","self_in_property_initialization","superfluous_disable_command","unhandled_throwing_task","unused_control_flow_label","unused_optional_binding","unused_setter_value","weak_delegate"]
EOF
    )"
    # pin_problems checks swiftlint_version.
    differs .swiftlint.yml "$want" "$(fence_after_label .swiftlint.yml "$1" |
        yq -r 'del(.swiftlint_version) | to_entries[] | .key + " " + (.value | to_json(0))')"
    differs dependabot.yml \
        '[{"package-ecosystem":"swift","directory":"/","schedule":{"interval":"weekly"},"groups":{"swift":{"patterns":["*"]}}}]' \
        "$(fence_after_label .github/dependabot.yml "$1" | yq -r 'to_json(0)')"
    want='for target in package.targets
where [.regular, .executable, .test, .macro].contains(target.type) {
    target.swiftSettings = (target.swiftSettings ?? []) + [.treatAllWarnings(as: .error)]
}'
    differs Package.swift "$want" "$(fence_after_label Package.swift "$1" | command sed -n '/^for /,$p')"
    # SwiftPM looks in Tests/ by default, which is not tests/ on Linux.
    [[ "$(fence_after_label Package.swift "$1" | command grep testTarget)" == *', path: "tests/ExampleTests")'* ]] ||
        command printf 'Package.swift: the test target has no path under tests/\n'
    differs .gitignore .build/ "$(fence_after_label .gitignore "$1")"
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
pre-commit.swift-format {"glob":"*.swift","run":"just fmt-swift {staged_files}","stage_fixed":true}
pre-commit.swiftlint {"glob":"*.swift","skip":[{"run":"! command -v swiftlint >/dev/null 2>&1"}],"run":"just lint-swift {staged_files}"}
pre-push.swift-format {"glob":["*.swift",".swift-format",".swift-version"],"run":"just fmt-swift-check"}
pre-push.swiftlint {"skip":[{"run":"! command -v swiftlint >/dev/null 2>&1"}],"run":"just lint-swift"}
pre-push.osv-scanner {"glob":"Package.resolved","skip":[{"run":"! command -v osv-scanner >/dev/null 2>&1"}],"run":"just audit-swift"}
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
swift-lint {"runs-on":"ubuntu-24.04","steps":[{"uses":"actions/checkout@<40-char-sha>"},{"run":"apt-get update -qq && apt-get install -y -qq --no-install-recommends curl unzip xz-utils"},{"run":"git config --global --add safe.directory \"$GITHUB_WORKSPACE\""},{"run":"bash bin/install-tools.sh"},{"run":"just install-swift-tools"},{"run":"just fmt-swift-check"},{"run":"just lint-swift"}]}
swift-test {"runs-on":"ubuntu-24.04","steps":[{"uses":"actions/checkout@<40-char-sha>"},{"run":"apt-get update -qq && apt-get install -y -qq --no-install-recommends curl unzip xz-utils"},{"run":"git config --global --add safe.directory \"$GITHUB_WORKSPACE\""},{"run":"bash bin/install-tools.sh"},{"run":"just test"}]}
swift-security {"runs-on":"ubuntu-24.04","steps":[{"uses":"actions/checkout@<40-char-sha>"},{"run":"apt-get update -qq && apt-get install -y -qq --no-install-recommends curl unzip xz-utils"},{"run":"git config --global --add safe.directory \"$GITHUB_WORKSPACE\""},{"run":"bash bin/install-tools.sh"},{"run":"just install-swift-tools"},{"run":"just audit-swift"}]}
EOF
            )"
        else
            # Core's before_script runs bin/install-tools.sh.
            n=2
            want="$(
                command cat <<'EOF'
swift-lint {"stage":"lint","script":["just install-swift-tools","just fmt-swift-check","just lint-swift"]}
swift-test {"stage":"test","script":["just test"]}
swift-security {"stage":"security","script":["just install-swift-tools","just audit-swift"]}
EOF
            )"
        fi
        section_yaml "CI job" "$n" "$1" >"$WORKDIR/ci.yml"
        differs "$platform" "$want" \
            "$(yq -r 'del(.[].image, .[].container) | to_entries[] | .key + " " + (.value | to_json(0))' "$WORKDIR/ci.yml")"
    done
}

# recipe_setup <slice-file> <dir> — a scratch repo with the slice's files, and
# tools in <dir>/bin that only record the arguments they are given.
recipe_setup() {
    local dir="$2" t
    command rm -rf "$dir"
    command mkdir -p "$dir/bin" "$dir/nogit" "$dir/tmp" "$dir/repo/tests"
    {
        command printf 'set positional-arguments\n\n'
        fence_after_label justfile "$1"
        command printf '\ntest *args:\n    cd / && bash "{{ justfile_directory() }}/tests/run.sh" "$@"\n'
    } >"$dir/repo/justfile"
    for t in .swift-version .swiftlint.yml tests/run.sh; do
        fence_after_label "$t" "$1" >"$dir/repo/$t"
    done

    command cat >"$dir/bin/swift" <<'EOF'
#!/bin/sh
name="${0##*/}"
case "$name $*" in
    "swift --version")
        [ -n "$STUB_SWIFT" ] || exit 1
        case "$STUB_OS" in
            Darwin*) echo "swift-driver version: 1.2.3 Apple Swift version $STUB_SWIFT (swiftlang-9.9.9)" ;;
            *) echo "Swift version $STUB_SWIFT (swift-$STUB_SWIFT-RELEASE)" ;;
        esac
        echo "Target: aarch64-unknown-linux-gnu"
        exit 0
        ;;
    "uname -s") echo "${STUB_OS% *}"; exit 0 ;;
    "uname -m") echo "${STUB_OS#* }"; exit 0 ;;
esac
{
    [ . -ef "$STUB_ROOT" ] || printf 'outside the repo root: '
    printf '%s' "$name"
    for a; do printf '[%s]' "$a"; done
} >>"$STUB_LOG"
case "$name" in
    curl)
        while [ "$1" != -o ]; do shift; done
        echo downloaded >"$2"
        ;;
    sha256sum) printf '<%s>' "$(cat)" >>"$STUB_LOG" ;;
    unzip) for a; do :; done; echo static >"$a/swiftlint-static" ;;
esac
# STUB_ONLY limits the failure to calls whose name or arguments contain it.
case "$name $*" in
    *"$STUB_ONLY"*) exit "$STUB_EXIT" ;;
esac
EOF
    # Without a template, macOS mktemp ignores TMPDIR, which would hide a leak.
    command cat >"$dir/bin/mktemp" <<EOF
#!/bin/sh
exec "$(command -v mktemp)" "\$@" "\$TMPDIR/list.XXXXXX"
EOF
    command printf '#!/bin/sh\nexit 1\n' >"$dir/nogit/git"
    for t in swiftlint osv-scanner uname curl sha256sum unzip; do
        command cp "$dir/bin/swift" "$dir/bin/$t"
    done
    command chmod +x "$dir"/bin/* "$dir/nogit/git"
    export TOOLS_BIN="$dir/tools bin" STUB_SWIFT STUB_OS="Linux x86_64"
    STUB_SWIFT="$(command cat "$dir/repo/.swift-version")"
    repo_git "$dir" init -q
}

# recipe_problems <slice-file> — runs the format, lint, audit and test recipes.
recipe_problems() {
    local dir="$WORKDIR/recipes" recipe call files out
    recipe_setup "$1" "$dir"
    # A tool given no files would read stdin or lint the whole directory.
    for recipe in fmt-swift fmt-swift-check lint-swift; do
        same "$recipe with no Swift files" "(nothing)" "$(recipe_run "$dir" "$recipe" </dev/null)(nothing)"
    done
    command mkdir -p "$dir/repo/Sources"
    command touch "$dir/repo/a b.swift" "$dir/repo/Sources/p.swift" "$dir/repo/é.swift" "$dir/repo/gone.swift"
    command ln -s nowhere "$dir/repo/link.swift"
    repo_git "$dir" add .
    # Deleted but not staged: git still lists it.
    command rm "$dir/repo/gone.swift"
    command touch "$dir/repo/untracked.swift"
    files='[Sources/p.swift][a b.swift][link.swift][é.swift]'
    for recipe in fmt-swift fmt-swift-check lint-swift; do
        case "$recipe" in
            fmt-swift) call='swift[format][format][--in-place][--parallel][--]' ;;
            fmt-swift-check) call='swift[format][lint][--strict][--parallel][--]' ;;
            *) call='swiftlint[lint][--quiet][--]' ;;
        esac
        same "$recipe with no arguments" "$call$files" "$(recipe_run "$dir" "$recipe")"
        [ "$recipe" = fmt-swift-check ] ||
            same "$recipe with one file" "${call}[a b.swift]" "$(recipe_run "$dir" "$recipe" "a b.swift")"
        # Without the file list, a recipe must fail rather than check nothing.
        same "$recipe when git fails" "just $recipe failed" "$(STUB_PATH="$dir/nogit:" recipe_run "$dir" "$recipe")"
    done
    for recipe in check-swift fmt-swift fmt-swift-check audit-swift test; do
        same "$recipe with another Swift" "just $recipe failed" "$(STUB_SWIFT="${STUB_SWIFT}0" recipe_run "$dir" "$recipe")"
    done
    same "check-swift on a Mac" "(nothing)" "$(STUB_OS="Darwin arm64" recipe_run "$dir" check-swift)(nothing)"
    same "check-swift on a Mac with another Swift" "just check-swift failed" \
        "$(STUB_OS="Darwin arm64" STUB_SWIFT="${STUB_SWIFT}0" recipe_run "$dir" check-swift)"
    # The hint matters most when there is no Swift at all.
    out="$(cd "$dir/repo" && env -u BASH_ENV STUB_SWIFT="" PATH="$dir/bin:$PATH" just check-swift 2>&1 || true)"
    case "$out" in
        *"run 'swiftly install'"*) ;;
        *) command printf 'check-swift gives no hint when swift fails\n' ;;
    esac
    command mv "$dir/repo/.swift-version" "$dir/pin"
    echo 6.5.0 >"$dir/repo/.swift-version"
    same "check-swift with a .0 pin" "(nothing)" "$(STUB_SWIFT=6.5 recipe_run "$dir" check-swift)(nothing)"
    same "check-swift with a .0 pin and a later Swift" "just check-swift failed" \
        "$(STUB_SWIFT=6.5.1 recipe_run "$dir" check-swift)"
    command mv "$dir/pin" "$dir/repo/.swift-version"
    call='swift[package][resolve][--force-resolved-versions]'
    same "audit-swift without Package.resolved" "$call" "$(recipe_run "$dir" audit-swift)"
    # SwiftPM fails when the lockfile is missing but needed, or stale.
    same "audit-swift when SwiftPM rejects the lockfile" "just audit-swift failed$call" \
        "$(STUB_EXIT=1 STUB_ONLY="swift package" recipe_run "$dir" audit-swift)"
    command touch "$dir/repo/Package.resolved"
    same audit-swift "${call}osv-scanner[scan][source][--lockfile][Package.resolved]" "$(recipe_run "$dir" audit-swift)"
    same "audit-swift when osv-scanner fails" "just audit-swift failed${call}osv-scanner[scan][source][--lockfile][Package.resolved]" \
        "$(STUB_EXIT=1 STUB_ONLY=osv-scanner recipe_run "$dir" audit-swift)"
    same tests/run.sh 'swift[test][--force-resolved-versions]' "$(recipe_run "$dir" test)"
    same "tests/run.sh with arguments" 'swift[test][--force-resolved-versions][--filter][^(A|B)[.]]' \
        "$(recipe_run "$dir" test --filter '^(A|B)[.]')"
    for recipe in fmt-swift fmt-swift-check lint-swift audit-swift test; do
        case "$(STUB_EXIT=1 recipe_run "$dir" "$recipe")" in
            "just $recipe failed"*) ;;
            *) command printf '%s passes when its tool fails\n' "$recipe" ;;
        esac
    done
    [ -z "$(command ls -A "$dir/tmp")" ] || command printf 'a recipe leaves a temporary file\n'
}

# install_problems <slice-file> — runs install-swift-tools with a stub curl,
# sha256sum and unzip.
install_problems() {
    local dir="$WORKDIR/install" os arch lint_sha osv_sha want got step
    recipe_setup "$1" "$dir"
    while read -r os arch lint_sha osv_sha; do
        want="curl[-fsSL][--retry][3][-o][TMP/swiftlint.zip][https://github.com/realm/SwiftLint/releases/download/$(lint_pin "$1")/swiftlint_linux_$arch.zip]"
        want+="curl[-fsSL][--retry][3][-o][TMP/osv-scanner][https://github.com/google/osv-scanner/releases/download/v$(osv_pin "$1")/osv-scanner_linux_$arch]"
        want+="sha256sum[--strict][-c][-]<$lint_sha  TMP/swiftlint.zip $osv_sha  TMP/osv-scanner>"
        want+='unzip[-q][TMP/swiftlint.zip][swiftlint-static][-d][TMP]'
        command rm -rf "$TOOLS_BIN"
        got="$(STUB_OS="${os/-/ }" recipe_run "$dir" install-swift-tools | command tr '\n' ' ' |
            command sed "s|$dir/tmp/list\.[A-Za-z0-9]*|TMP|g")"
        same "install-swift-tools on $os" "$want" "$got"
        same "installed swiftlint" static "$(command cat "$TOOLS_BIN/swiftlint" 2>/dev/null)"
        same "installed osv-scanner" downloaded "$(command cat "$TOOLS_BIN/osv-scanner" 2>/dev/null)"
        [ -x "$TOOLS_BIN/swiftlint" ] && [ -x "$TOOLS_BIN/osv-scanner" ] ||
            command printf 'an installed tool is not executable\n'
    done <<'EOF'
Linux-x86_64 amd64 caeed6f4a679c35539ffaf124f6c4ab4a8416917f7d8796279dc52b74026059d 57f5f728d1d2e5fe74c38e9e900d3ce707316b206360cfc3a798eb997d183b1f
Linux-aarch64 arm64 9ffa52f478e6d8eb485d37d14715ffac90abc81c58f3370d598bf75be05605f8 883a9bd165b837e92a745ec87d7a307d663420009f553d1a78415a399a7d63fc
Linux-arm64 arm64 9ffa52f478e6d8eb485d37d14715ffac90abc81c58f3370d598bf75be05605f8 883a9bd165b837e92a745ec87d7a307d663420009f553d1a78415a399a7d63fc
EOF
    # Without TOOLS_BIN the tools go to core's default directory.
    (unset TOOLS_BIN && HOME="$dir/home" recipe_run "$dir" install-swift-tools) >/dev/null
    [ -x "$dir/home/.local/bin/swiftlint" ] ||
        command printf 'install-swift-tools without TOOLS_BIN does not use ~/.local/bin\n'
    same "install-swift-tools on a Mac" "just install-swift-tools failed" \
        "$(STUB_OS="Darwin arm64" recipe_run "$dir" install-swift-tools)"
    for step in SwiftLint/releases osv-scanner/releases sha256sum unzip; do
        command rm -rf "$TOOLS_BIN"
        case "$(STUB_EXIT=1 STUB_ONLY="$step" recipe_run "$dir" install-swift-tools)" in
            "just install-swift-tools failed"*) ;;
            *) command printf 'install-swift-tools passes when %s fails\n' "$step" ;;
        esac
        [ ! -e "$TOOLS_BIN" ] || command printf 'install-swift-tools installs a tool when %s fails\n' "$step"
    done
    [ -z "$(command ls -A "$dir/tmp")" ] || command printf 'install-swift-tools leaves temporary files\n'
}

# selector_command_problems <slice-file> — runs the selector's command with a
# `swift` that prints a package description, in the form Swift 6.4.4 prints it.
selector_command_problems() {
    local dir="$WORKDIR/selector" file want
    command mkdir -p "$dir/bin"
    command awk '/^\*\*Selector\.\*\*/ { s = 1 } p && /^```$/ { exit } p { print } s && /^```bash$/ { p = 1 }' "$1" >"$dir/cmd.sh"
    # AppTests reaches Core only through App, and Core-Tests reaches it twice.
    # Core-Tests' module name differs from its target name. Bare
    # has no test, and CoreX only looks like Core.
    command cat >"$dir/bin/swift" <<'EOF'
#!/bin/sh
[ "$*" = "package describe --type json" ] || exit 1
cat <<'JSON'
{"name":"Example","targets":[
{"name":"Core-Tests","c99name":"Core_Tests","path":"tests/CoreTests","target_dependencies":["Core","App"],"type":"test"},
{"name":"AppTests","c99name":"AppTests","path":"tests/AppTests","target_dependencies":["App"],"type":"test"},
{"name":"CoreXTests","c99name":"CoreXTests","path":"tests/CoreXTests","target_dependencies":["CoreX"],"type":"test"},
{"name":"Core","c99name":"Core","path":"Sources/Core","type":"library"},
{"name":"CoreX","c99name":"CoreX","path":"Sources/CoreX","type":"library"},
{"name":"Bare","c99name":"Bare","path":"Sources/Bare","type":"library"},
{"name":"App","c99name":"App","path":"Sources/App","target_dependencies":["Core"],"product_dependencies":["Bare"],"type":"library"}
]}
JSON
EOF
    command chmod +x "$dir/bin/swift"
    while read -r file want; do
        # The brackets keep an empty selection from looking like a missing value.
        same "selector for $file" "[$want]" \
            "[$(env -u BASH_ENV file="$file" PATH="$dir/bin:$PATH" bash "$dir/cmd.sh")]"
    done <<'EOF'
Sources/Core/a.swift ^(AppTests|Core_Tests)[.]
Sources/Core/Resources/a.json ^(AppTests|Core_Tests)[.]
Sources/App/a.swift ^(AppTests|Core_Tests)[.]
Sources/CoreX/a.swift ^(CoreXTests)[.]
tests/CoreTests/a.swift ^(Core_Tests)[.]
Sources/Bare/a.swift
README.md
EOF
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
    for check in pin provisional config hook ci recipe install selector_command layering; do
        assert_output_empty "$("${check}_problems" "$SLICE")" "swift.md has no $check problems"
    done
}

# --- Fixtures: every check must fire -----------------------------------------

test_fixture_pins() {
    broken pin_problems '6.4.4 comes with Xcode' '6.4.3 comes with Xcode' 'Swift in the macOS decision'
    broken pin_problems $'\n6.4.4\n' $'\n6.4.5\n' 'swift table row: want "6.4.5", got "6.4.4"'
    broken pin_problems $'\n6.4.4\n' $'\n6.4.5\n' 'swift-format table row: want "6.4.5"'
    broken pin_problems $'\n6.4.4\n' $'\n6.4\n' '.swift-version is not an exact version: "6.4"'
    broken pin_problems 'container: swift:6.4.4-trixie' 'container: swift:latest' 'swift-lint image: want'
    broken pin_problems 'image: swift:6.4.4-trixie' 'image: swift:6.4-trixie' 'swift-lint image: want'
    broken pin_problems $'  container: swift:6.4.4-trixie\n' '' 'jobs with a Swift image: want'
    broken pin_problems $'  container: swift:6.4.4-trixie\n  steps:' $'  steps:' 'jobs with a Swift image: want'
    broken pin_problems $'  stage: security\n  image: swift:6.4.4-trixie\n' $'  stage: security\n' 'jobs with a Swift image: want'
    broken pin_problems '// swift-tools-version: 6.2' '// swift-tools-version: 6.3' 'oldest Swift table row: want "6.3 (floor)"'
    broken pin_problems '// swift-tools-version: 6.2' '// swift-tools-version: 6.1' 'tools version "6.1" is not between'
    broken pin_problems '// swift-tools-version: 6.2' '// swift-tools-version: 6.5' 'tools version "6.5" is not between'
    broken pin_problems 'swiftlint_version: 0.65.1' 'swiftlint_version: 0.66.0' 'swiftlint table row: want "0.66.0"'
    broken pin_problems 'swiftlint_version: 0.65.1' 'x: 1' 'swiftlint pin is not an exact version: ""'
    broken pin_problems 'osv_scanner_version := "2.8.1"' 'osv_scanner_version := "2.8.2"' 'osv-scanner table row: want "2.8.2"'
    broken pin_problems 'osv_scanner_version := "2.8.1"' 'osv_scanner_version := "latest"' 'osv-scanner pin is not an exact version'
}

test_fixture_provisional() {
    broken provisional_problems '**Provisional.**' 'Final.' 'no **Provisional.** paragraph'
    broken provisional_problems '- **Validation on a real project.**' '- **Other.**' 'does not list validation'
}

test_fixture_config() {
    have_tools || return 0
    broken config_problems '"spaces": 4' '"spaces": 2' '.swift-format: -{'
    broken config_problems 'strict: true' 'strict: false' '.swiftlint.yml: -strict true'
    broken config_problems $'  - force_try\n' '' '.swiftlint.yml: -only_rules'
    broken config_problems $'excluded:\n  - .build\n' '' '.swiftlint.yml: -excluded'
    broken config_problems 'package-ecosystem: swift' 'package-ecosystem: npm' 'dependabot.yml: -['
    broken config_problems ', path: "tests/ExampleTests"' '' 'the test target has no path under tests/'
    broken config_problems 'as: .error' 'as: .warning' 'Package.swift: -    target.swiftSettings'
    broken config_problems '.executable, .test' '.executable' 'Package.swift: -where'
    broken config_problems $'\n.build/\n' $'\nbuild/\n' '.gitignore: -.build/'
}

test_fixture_hooks() {
    have_tools || return 0
    local guard=$'skip:\n        - run: "! command -v swift >/dev/null 2>&1"\n      '
    local lint_guard=$'      skip:\n        - run: "! command -v swiftlint >/dev/null 2>&1"\n'
    broken hook_problems 'run: just fmt-swift {' "${guard}run: just fmt-swift {" 'hook: -pre-commit.swift-format'
    broken hook_problems 'run: just fmt-swift-check' "${guard}run: just fmt-swift-check" 'hook: -pre-push.swift-format'
    broken hook_problems 'run: just test' "${guard}run: just test" 'hook: +pre-push.tests {"glob":"*","skip"'
    broken hook_problems "$lint_guard" '' 'hook: -pre-commit.swiftlint'
    broken hook_problems 'command -v osv-scanner' 'command -v swiftlint' 'hook: -pre-push.osv-scanner'
    broken hook_problems $'        - ".swift-version"\n' '' 'hook: -pre-push.swift-format'
    broken hook_problems $'swiftlint:\n      skip:' $'swiftlint:\n      glob: "*.swift"\n      skip:' 'hook: -pre-push.swiftlint'
    broken hook_problems $'      stage_fixed: true\n' '' 'hook: -pre-commit.swift-format'
    broken hook_problems $'pre-push:\n  commands:' $'pre-push:\n  skip: true\n  commands:' 'hook: -pre-push keys: commands'
}

test_fixture_ci() {
    have_tools || return 0
    broken ci_problems '    - run: just audit-swift' '    - run: just audit-swift || true' 'GitHub: +swift-security'
    broken ci_problems $'    - run: just fmt-swift-check\n' '' 'GitHub: -swift-lint'
    broken ci_problems $'    - run: git config --global --add safe.directory "$GITHUB_WORKSPACE"\n' '' 'GitHub: -swift-lint'
    broken ci_problems 'actions/checkout@<40-char-sha>' 'actions/checkout@main' 'GitHub: +swift-lint'
    broken ci_problems '    - run: just test' $'    - run: just test\n      continue-on-error: true' 'GitHub: +swift-test'
    broken ci_problems $'    - just lint-swift\n' '' 'GitLab: -swift-lint'
    broken ci_problems '  stage: security' $'  stage: security\n  allow_failure: true' 'GitLab: +swift-security'
}

test_fixture_recipes() {
    have_tools || return 0
    local list="git ls-files -z '*.swift' >\"\$list\"" at
    broken recipe_problems 'fmt-swift *files: check-swift' 'fmt-swift *files:' 'fmt-swift with another Swift: want'
    broken recipe_problems 'fmt-swift-check: check-swift' 'fmt-swift-check:' 'fmt-swift-check with another Swift: want'
    broken recipe_problems $'just check-swift\n' '' 'test with another Swift: want'
    broken recipe_problems 's/.*Swift version' 's/^Swift version' 'check-swift on a Mac: want'
    broken recipe_problems 's/.*Swift version' 's/.*Apple Swift version' 'fmt-swift with no arguments: want'
    broken recipe_problems '--in-place --parallel -- "$@"' '--in-place --parallel -- $@' 'fmt-swift with one file: want'
    broken recipe_problems 'format lint --strict' 'format lint' 'fmt-swift-check with no arguments: want'
    broken recipe_problems '[ "$#" -eq 0 ] || swift format format' 'swift format format' 'fmt-swift with no Swift files: want'
    broken recipe_problems '[ "$#" -eq 0 ] || swift format lint' 'swift format lint' 'fmt-swift-check with no Swift files: want'
    broken recipe_problems '[ "$#" -eq 0 ] || swiftlint' 'swiftlint' 'lint-swift with no Swift files: want'
    broken recipe_problems 'swiftlint lint --quiet -- "$@"' 'swiftlint lint --quiet -- "$@" || true' 'lint-swift passes when its tool fails'
    broken recipe_problems 'lint --strict --parallel -- "$@"' 'lint --strict --parallel -- "$@" || true' 'fmt-swift-check passes when its tool fails'
    # The first match is in fmt-swift; `\n    ` and four spaces reach fmt-swift-check's.
    for at in 'fmt-swift|        ' $'fmt-swift-check|\n    '; do
        broken recipe_problems "${at#*|}$list" "${at#*|}$list || true" "${at%%|*} when git fails: want"
        broken recipe_problems "${at#*|}while IFS= read -r -d '' f; do if [ -e \"\$f\" ] || [ -L \"\$f\" ]" \
            "${at#*|}while IFS= read -r -d '' f; do if [ -n \"\$f\" ]" "${at%%|*} with no arguments: want"
        broken recipe_problems "${at#*|}trap 'rm -f \"\$list\"' EXIT" "${at#*|}:" 'a recipe leaves a temporary file'
    done
    broken recipe_problems $'\\1/p\')" || true' $'\\1/p\')"' 'check-swift gives no hint when swift fails'
    broken recipe_problems 'have="$have.0"' ':' 'check-swift with a .0 pin: want'
    broken recipe_problems 'audit-swift: check-swift' 'audit-swift:' 'audit-swift with another Swift: want'
    broken recipe_problems 'resolve --force-resolved-versions' 'resolve --force-resolved-versions || true' 'audit-swift when SwiftPM rejects the lockfile: want'
    broken recipe_problems 'package resolve --force-resolved-versions' 'package resolve' 'audit-swift: want'
    broken recipe_problems 'if [ ! -e Package.resolved ]' 'if false' 'audit-swift without Package.resolved: want'
    broken recipe_problems '--lockfile Package.resolved' '--lockfile Package.resolved || true' 'audit-swift when osv-scanner fails: want'
    broken recipe_problems 'swift test --force-resolved-versions "$@"' 'swift test "$@"' 'tests/run.sh: want'
    broken recipe_problems 'swift test --force-resolved-versions "$@"' 'swift test --force-resolved-versions' 'tests/run.sh with arguments: want'
    broken recipe_problems $'just check-swift\n' $'just check-swift\ncd /\n' 'outside the repo root: '
}

test_fixture_install() {
    have_tools || return 0
    broken install_problems 'swiftlint_sha=caeed' 'swiftlint_sha=caeee' 'install-swift-tools on Linux-x86_64: want'
    broken install_problems 'osv_scanner_sha=883a' 'osv_scanner_sha=883b' 'install-swift-tools on Linux-aarch64: want'
    broken install_problems 'Linux-aarch64 | Linux-arm64)' 'Linux-aarch64)' 'install-swift-tools on Linux-arm64: want'
    broken install_problems 'sha256sum --strict -c' 'sha256sum -c' 'install-swift-tools on Linux-x86_64: want'
    broken install_problems 'sha256sum --strict -c -' 'sha256sum --strict -c - || true' 'install-swift-tools passes when sha256sum fails'
    broken install_problems 'download/$swiftlint_version/' 'latest/download/' 'install-swift-tools on Linux-x86_64: want'
    broken install_problems 'swiftlint.zip" swiftlint-static' 'swiftlint.zip" swiftlint' 'install-swift-tools on Linux-x86_64: want'
    broken install_problems 'install -m 0755 "$tmp/osv-scanner"' 'install -m 0644 "$tmp/osv-scanner"' 'an installed tool is not executable'
    broken install_problems '${TOOLS_BIN:-$HOME/.local/bin}' '${TOOLS_BIN:-$HOME/bin}' 'without TOOLS_BIN does not use'
    broken install_problems "trap 'rm -rf \"\$tmp\"' EXIT" ':' 'install-swift-tools leaves temporary files'
    broken install_problems '        *)' '        Darwin*) arch=arm64 swiftlint_sha=x osv_scanner_sha=x ;;
        *)' 'install-swift-tools on a Mac: want'
}

test_fixture_selector() {
    have_tools || return 0
    broken selector_command_problems '| users
    | select' '
    | select' 'selector for Sources/Core/a.swift: want'
    broken selector_command_problems 'index($n)) | users)' 'index($n)) | .)' 'selector for Sources/Core/a.swift: want'
    broken selector_command_problems '| .c99name' '| .name' 'selector for tests/CoreTests/a.swift: want'
    broken selector_command_problems '($dir + "/")' '($dir)' 'selector for Sources/CoreX/a.swift: want'
    broken selector_command_problems 'select(.type == "test") | ' '' 'selector for Sources/Bare/a.swift: want'
    broken selector_command_problems '| select(length > 0) ' '' 'selector for README.md: want'
    broken selector_command_problems '| unique ' '' 'selector for Sources/Core/a.swift: want'
}

test_fixture_layering() {
    have_tools || return 0
    broken layering_problems 'run: just lint-swift' 'run: swiftlint' 'does not call just: swiftlint'
    broken layering_problems "git ls-files -z '*.swift'" "git ls-files -z 'src/*.swift'" "!= recipe 'fmt-swift'"
    broken layering_problems 'audit-swift:' 'audit-swiftly:' "calls recipe 'audit-swift', which the justfile does not define"
}

run_test test_slice "The slice agrees with itself"
run_test test_fixture_pins "Fixture: each version mismatch is reported"
run_test test_fixture_provisional "Fixture: a missing provisional mark is reported"
run_test test_fixture_config "Fixture: a weakened config is reported"
run_test test_fixture_hooks "Fixture: a wrong guard, glob or stage is reported"
run_test test_fixture_ci "Fixture: a weakened or skippable CI job is reported"
run_test test_fixture_recipes "Fixture: a recipe with the wrong arguments is reported"
run_test test_fixture_install "Fixture: an unverified or misplaced install is reported"
run_test test_fixture_selector "Fixture: a selector command that picks the wrong tests is reported"
run_test test_fixture_layering "Fixture: a hook that bypasses just is reported"

generate_report

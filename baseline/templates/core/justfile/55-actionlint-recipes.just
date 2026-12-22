
# Lint GitHub workflows. No arguments: every tracked workflow.
lint-actions *files:
    #!/usr/bin/env bash
    set -euo pipefail
    if [ "$#" -eq 0 ]; then
        list="$(mktemp)"
        trap 'rm -f "$list"' EXIT
        git ls-files -z '.github/workflows/*.yml' '.github/workflows/*.yaml' >"$list"
        while IFS= read -r -d '' f; do if [ -e "$f" ] || [ -L "$f" ]; then set -- "$@" "$f"; fi; done <"$list"
    fi
    [ "$#" -eq 0 ] || actionlint -- "$@"

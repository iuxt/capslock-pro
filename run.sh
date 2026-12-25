#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p .build

compile() {
    local output="$1"
    shift
    local input
    for input in "$@" run.sh; do
        if [[ ! -x ".build/$output" || "$input" -nt ".build/$output" ]]; then
            local tmp
            tmp="$(mktemp -d .build/compile.XXXXXX)"
            if ! swiftc -O "$@" -o "$tmp/$output"; then
                rm -f "$tmp/$output"
                rmdir "$tmp"
                return 1
            fi
            mv -f "$tmp/$output" ".build/$output"
            rmdir "$tmp"
            break
        fi
    done
}

case "${1:-status}" in
    status)
        compile capslock-pro src/keyboard/*.swift
        exec .build/capslock-pro status ;;
    build|start)
        compile capslock-pro src/keyboard/*.swift
        for tool in move-window-display display-brightness; do
            compile "$tool" "src/$tool.swift"
        done
        if [[ "$1" != build ]]; then exec .build/capslock-pro "$1"; fi
        echo "已编译到 .build/" ;;
    restore)
        # Recovery must also work if the latest source edits don't compile.
        if [[ ! -x .build/capslock-pro ]]; then compile capslock-pro src/keyboard/*.swift; fi
        exec .build/capslock-pro restore ;;
    test)
        compile tests src/keyboard/Keyboard.swift src/keyboard/Mapping.swift tests/keyboard/main.swift
        exec .build/tests ;;
    *) echo '用法：./run.sh status | build | start | restore | test' >&2; exit 2 ;;
esac

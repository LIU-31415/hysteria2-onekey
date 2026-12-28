#!/usr/bin/env bash
# Shared by the isolated Bash suites. No system accounts or privileges required.
HY2_TEST_ROOT="$(mktemp -d /tmp/hy2-tests.XXXXXX)" || exit 1
readonly HY2_TEST_ROOT
export HY2_TEST_ROOT HY2_TEST_MODE=1
trap 'rm -rf -- "$HY2_TEST_ROOT"' EXIT

# shellcheck source=../hysteria.sh
source "$(dirname "${BASH_SOURCE[0]}")/../hysteria.sh"

# Keep real copies and modes. Only a deployed service has a hysteria group.
install() {
    local -a opts=()
    if [[ "$1" == -d && "$OSTYPE" =~ ^(msys|cygwin) ]]; then mkdir -p -- "${!#}"; return; fi
    while (($#)); do
        case "$1" in
            -o|-g) shift 2 ;;
            *) opts+=("$1"); shift ;;
        esac
    done
    command install "${opts[@]}"
}

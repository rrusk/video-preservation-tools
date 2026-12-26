#!/usr/bin/env bash
# Test environment: sourced by the test runners and run_all_tests_wrapper.sh.
#
# use_repo_venv ROOT puts ROOT/.venv/bin first on PATH, as activating the
# environment would, so a runner and every tool it starts use the test
# environment that tests/setup_env.sh makes. Nothing changes when there is no
# .venv, when its Python no longer runs, or when python3 is already .venv's
# (it is active, or CI has put it on PATH).

# This is a sourced library; direct execution only exposes its identity/help.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
VERSION="1.0.0"
    case ${1:-} in
        -V|--version) printf '%s %s\n' "${0##*/}" "$VERSION" ;;
        -h|--help|'') printf 'Usage: source tests/lib/python_env.sh\nPuts the test environment, .venv, first on PATH for the test runners.\n  -V, --version  Print the version.\n' ;;
        *) printf "[ERROR] unknown option: %s\n" "$1" >&2
           printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
           exit 2 ;;
    esac
    exit 0
fi

use_repo_venv() {
    local venv=$1/.venv
    if [[ ! -x $venv/bin/python3 || $(command -v python3) == "$venv/bin/python3" ]]; then
        return 0
    fi
    export VIRTUAL_ENV=$venv
    export PATH=$venv/bin:$PATH
    hash -r
    return 0
}

#!/usr/bin/env bash
# ==============================================================================
# Script Name: install_gpac.sh
# Description: Builds GPAC's MP4Box from source and installs it, for Ubuntu
#              releases whose archive has no gpac package (26.04 and later).
#              Every machine builds the one release named below, so the tools
#              and their tests, here and in CI, use the same MP4Box.
# ==============================================================================

{
VERSION="1.0.0"

# The release every machine builds, and the commit its tag must name.
GPAC_TAG=v26.07.0
GPAC_COMMIT=a07cbfff238a331233e11e916f9fb185d5da8604
GPAC_URL=https://github.com/gpac/gpac.git
PREFIX=/opt/gpac-${GPAC_TAG#v}
LINK=/usr/local/bin/MP4Box
WORK=''

usage() {
    cat <<EOF
Usage:
  install_gpac.sh

Description:
  Builds MP4Box from GPAC ${GPAC_TAG#v}, the release the tools are tested with,
  and installs it in $PREFIX, with $LINK linking to it.
  Ubuntu 26.04 has no gpac package. The build is GPAC's minimal static one:
  it has the core muxing the tools use (-add, -chap, -par) and needs only zlib.
  The source comes from GitHub and is checked against the release's commit.
  The build runs as you; sudo copies the result into place.

  It does nothing when that MP4Box is installed already, and it never replaces
  a $LINK it did not make. To remove what it installs:
    sudo rm -rf $PREFIX $LINK

Options:
  -h, --help     Show this help and exit.
  -V, --version  Show the version and exit.

Dependencies:
  git, a C compiler, make, pkg-config and zlib's headers (on Ubuntu:
  sudo apt install build-essential pkg-config git zlib1g-dev), sudo, and
  internet access
EOF
}

usage_error() {
    printf '[ERROR] %s\n' "$1" >&2
    printf "Try 'install_gpac.sh --help' for more information.\n" >&2
    exit 2
}

error() {
    printf '[ERROR] %s\n' "$1" >&2
}

as_root() {
    if ((EUID == 0)); then
        "$@"
    else
        sudo -- "$@"
    fi
}

# reports_release BINARY RELEASE: BINARY runs, succeeds and says it is GPAC
# RELEASE.
reports_release() {
    local out
    [[ -x $1 ]] || return 1
    out=$("$1" -version 2>&1) || return 1
    [[ $out =~ GPAC\ version\ ${2//./\\.}([^0-9]|$) ]]
}

# made_here LINK: LINK is a link this script made, to /opt/gpac-*/bin/MP4Box.
made_here() {
    [[ -L $1 && $(readlink -- "$1") =~ ^/opt/gpac-[0-9][0-9.]*/bin/MP4Box$ ]]
}

# Ends with the verdict: whether the MP4Box the tools find is the one installed.
check_path() {
    local release=$1 first
    hash -r
    first=$(command -v MP4Box) || first=''
    if [[ $first != "$LINK" ]]; then
        printf '[WARNING] The tools find %s, not %s. Remove that MP4Box (for Ubuntu'"'"'s: sudo apt purge gpac) or put %s first on PATH.\n' \
            "${first:-no MP4Box on PATH}" "$LINK" "${LINK%/*}" >&2
        printf 'Verdict: MP4Box %s is installed in %s, but the tools do not find it first.\n' "$release" "$PREFIX"
        return 1
    fi
    printf 'Verdict: MP4Box %s is installed in %s, and the tools find it as %s.\n' "$release" "$PREFIX" "$LINK"
}

main() {
    set -euo pipefail
    while (($#)); do
        case $1 in
            -h | --help)
                usage
                return 0
                ;;
            -V | --version)
                printf 'install_gpac.sh %s\n' "$VERSION"
                return 0
                ;;
            -*) usage_error "Unknown option: $1" ;;
            *) usage_error "Unexpected argument: $1" ;;
        esac
    done

    local release=${GPAC_TAG#v} reports old='' tool head
    local -a missing=()
    reports=${release%.*} # MP4Box calls v26.07.0 "26.07"

    if [[ -L $LINK && $(readlink -- "$LINK") == "$PREFIX/bin/MP4Box" ]] \
        && reports_release "$PREFIX/bin/MP4Box" "$reports"; then
        printf '[INFO] MP4Box %s is installed already.\n' "$reports"
        check_path "$reports"
        return
    fi
    if [[ -e $LINK || -L $LINK ]]; then
        if ! made_here "$LINK"; then
            error "$LINK is not a link install_gpac.sh made; it was left alone."
            return 1
        fi
        old=$(readlink -- "$LINK")
        old=${old%/bin/MP4Box}
        [[ $old != "$PREFIX" ]] || old=''
    fi
    if [[ -e $PREFIX ]] && ! reports_release "$PREFIX/bin/MP4Box" "$reports"; then
        error "$PREFIX is there, but its MP4Box does not run as GPAC $reports. Remove it (sudo rm -rf $PREFIX) and run install_gpac.sh again."
        return 1
    fi

    if [[ ! -e $PREFIX ]]; then
        for tool in git cc make pkg-config; do
            command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
        done
        if ((${#missing[@]} == 0)) && ! pkg-config --exists zlib; then
            missing+=("zlib's headers")
        fi
        if ((${#missing[@]})); then
            error "The build needs ${missing[*]}. On Ubuntu: sudo apt install build-essential pkg-config git zlib1g-dev"
            return 1
        fi

        WORK=$(mktemp -d)
        trap 'rm -rf -- "$WORK"' EXIT
        printf '\n=== Fetching GPAC %s ===\n' "$release"
        if ! git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$GPAC_TAG" \
            -- "$GPAC_URL" "$WORK/gpac"; then
            error "git could not fetch $GPAC_TAG from $GPAC_URL; see its messages above."
            return 1
        fi
        head=$(git -C "$WORK/gpac" rev-parse HEAD)
        if [[ $head != "$GPAC_COMMIT" ]]; then
            error "$GPAC_TAG names commit $head, not $GPAC_COMMIT, which install_gpac.sh checked; nothing was built."
            return 1
        fi

        printf '\n=== Building MP4Box (GPAC'"'"'s minimal static build) ===\n'
        if ! (cd "$WORK/gpac" && ./configure --prefix="$PREFIX" --static-bin && make -j"$(nproc)"); then
            error "The build failed; see its messages above."
            return 1
        fi
        if ! make -C "$WORK/gpac" install DESTDIR="$WORK/stage"; then
            error "The build could not be staged for installing; see the messages above."
            return 1
        fi
        if ! reports_release "$WORK/stage$PREFIX/bin/MP4Box" "$reports"; then
            error "The MP4Box built does not run as GPAC $reports."
            return 1
        fi
    fi

    printf '\n=== Installing in %s ===\n' "$PREFIX"
    if ! as_root true; then
        error "sudo did not run; nothing was installed."
        return 1
    fi
    # Look again: sudo may have waited a long time for a password.
    if [[ (-e $LINK || -L $LINK) ]] && ! made_here "$LINK"; then
        error "$LINK changed while sudo waited; nothing was installed."
        return 1
    fi
    if [[ -n $WORK ]]; then
        if [[ -e $PREFIX ]]; then
            error "$PREFIX appeared while sudo waited; nothing was installed."
            return 1
        fi
        as_root mkdir -p -- "${PREFIX%/*}"
        as_root cp -R --preserve=mode,timestamps -- "$WORK/stage$PREFIX" "$PREFIX"
    fi
    as_root ln -sfn -- "$PREFIX/bin/MP4Box" "$LINK"
    printf '[INFO] %s now runs %s/bin/MP4Box.\n' "$LINK" "$PREFIX"
    if [[ -n $old ]]; then
        printf '[INFO] Nothing uses %s any more; remove it with: sudo rm -rf %s\n' "$old" "$old"
    fi

    check_path "$reports"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
    exit $?
fi
} # end pre-parsed script group

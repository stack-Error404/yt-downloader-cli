#!/usr/bin/env bash
set -u

# Compara versões "X.Y.Z" (sem sufixos). Retorna 0 se $1 > $2.
version_gt() {
    local a=$1 b=$2
    local -a av bv
    IFS=. read -r -a av <<<"$a"
    IFS=. read -r -a bv <<<"$b"
    local i x y
    for ((i = 0; i < 3; i++)); do
        x=${av[i]:-0}; y=${bv[i]:-0}
        [[ "$x" =~ ^[0-9]+$ ]] || x=0
        [[ "$y" =~ ^[0-9]+$ ]] || y=0
        if ((10#$x > 10#$y)); then return 0; fi
        if ((10#$x < 10#$y)); then return 1; fi
    done
    return 1
}

enforce_min_version() {
    local min_file="$HOME/.local/share/error404-media-console/min-version"
    [[ -f "$min_file" ]] || return 0
    local min
    min=$(<"$min_file")
    min=${min//[$' \t\r\n']/}
    [[ -n "$min" ]] || return 0
    if version_gt "$min" "$1"; then
        printf 'Esta cópia (v%s) foi substituída por uma atualização já confirmada (v%s ou mais recente).\n' "$1" "$min" >&2
        exit 1
    fi
}

check_dependencies() {
    local missing=()
    command -v yt-dlp >/dev/null 2>&1 || missing+=(yt-dlp)
    command -v ffmpeg >/dev/null 2>&1 || missing+=(ffmpeg)
    if ((${#missing[@]})); then
        printf '%sDependências ausentes: %s%s\n' "$RED" "${missing[*]}" "$RESET" >&2
        exit 1
    fi
}

# Dispatch for CLI testing
if [[ $# -gt 0 ]]; then
    func="$1"
    shift
    case "$func" in
        version_gt|enforce_min_version|check_dependencies)
            $func "$@"
            ;;
        *)
            echo "Unknown function: $func" >&2
            exit 1
            ;;
    esac
fi

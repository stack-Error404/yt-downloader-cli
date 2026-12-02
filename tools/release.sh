#!/usr/bin/env bash
# Publica uma nova versao do Error404 // Media Console.
#
# Fluxo completo:
#   1. Le a versao atual do arquivo "yt".
#   2. Calcula (patch +1) ou usa a versao informada.
#   3. Atualiza a versao em yt, yt.ps1, install.sh, install.ps1, README,
#      docs/index.html e testes.
#   4. Recalcula o checksums.sha256.
#   5. Valida sintaxe e roda os testes.
#   6. Faz commit, cria a tag vX.Y.Z e envia main + tag ao GitHub.
#   7. Verifica se a release publicada tem os mesmos checksums.
#
# Uso:
#   bash tools/release.sh                 # 1.3.1 -> 1.3.2
#   bash tools/release.sh 2.0.0
#   bash tools/release.sh 2.0.0 -m "feat: nova interface"
#   bash tools/release.sh 1.3.5 --dry-run
#   bash tools/release.sh 1.3.5 --skip-tests --skip-push
set -euo pipefail

project_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
cd "$project_dir"

version_arg=''
commit_message=''
skip_tests=0
skip_push=0
skip_verify=0
force=0
dry_run=0

usage() { sed -n '2,26p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

while (($#)); do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        -m|--message) [[ $# -ge 2 ]] || { printf 'Falta o texto de -m/--message.\n' >&2; exit 2; }; commit_message=$2; shift 2 ;;
        --skip-tests) skip_tests=1; shift ;;
        --skip-push) skip_push=1; shift ;;
        --skip-verify) skip_verify=1; shift ;;
        --force|-f) force=1; shift ;;
        --dry-run|-n) dry_run=1; shift ;;
        -*) printf 'Opcao desconhecida: %s\n' "$1" >&2; exit 2 ;;
        *) [[ -z $version_arg ]] || { printf 'Versao informada duas vezes.\n' >&2; exit 2; }; version_arg=$1; shift ;;
    esac
done

die() { printf 'Erro: %s\n' "$*" >&2; exit 1; }
info() { printf '%s\n' "$*"; }
step() { printf '\033[36m%s\033[0m\n' "$*"; }
ok() { printf '  \033[32m%s\033[0m\n' "$*"; }
warn() { printf '  \033[33m%s\033[0m\n' "$*"; }

for required in yt yt.ps1 install.sh install.ps1 checksums.sha256; do
    [[ -f $required ]] || die "arquivo obrigatorio ausente: $required"
done

# --- Versao atual ------------------------------------------------------------
current=$(sed -nE 's/^VERSION="([0-9]+\.[0-9]+\.[0-9]+)".*/\1/p' yt | head -n1)
[[ -n $current ]] || die 'nao foi possivel ler VERSION="x.y.z" do arquivo yt'

# --- Nova versao -------------------------------------------------------------
new_version=${version_arg:-}
if [[ -z $new_version ]]; then
    IFS=. read -r major minor patch <<<"$current"
    new_version="$major.$minor.$((patch + 1))"
fi
new_version=${new_version#v}
new_version=${new_version#V}
[[ $new_version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "versao invalida: '$new_version' (use X.Y.Z)"
[[ $new_version != "$current" ]] || die "a nova versao ($new_version) e igual a atual"
[[ -n $commit_message ]] || commit_message="release: v$new_version"

# --- Checagens do repositorio -----------------------------------------------
git rev-parse --git-dir >/dev/null 2>&1 || die 'este diretorio nao e um repositorio git'

dirty=$(git status --porcelain)
branch=$(git rev-parse --abbrev-ref HEAD)
tag_exists=0
git rev-parse -q --verify "refs/tags/v$new_version" >/dev/null && tag_exists=1

printf '\nRelease: v%s -> v%s\nBranch : %s\nMensagem: %s\n\n' "$current" "$new_version" "$branch" "$commit_message"

if ((dry_run)); then
    printf '\033[33mModo --dry-run: nenhuma alteracao sera feita.\033[0m\n'
    if [[ -n $dirty ]] && ((!force)); then
        printf '  \033[33mAVISO: ha alteracoes nao commitadas; a release real pediria confirmacao para inclui-las.\033[0m\n'
    fi
    if [[ $branch != 'main' ]] && ((!force)); then
        printf '  \033[33mAVISO: branch atual e %s; a release real exigiria --force.\033[0m\n' "$branch"
    fi
    if ((tag_exists)); then
        printf '  \033[33mAVISO: a tag v%s ja existe; escolha outra versao.\033[0m\n' "$new_version"
    fi
    info 'Arquivos que seriam atualizados:'
    for f in yt yt.ps1 install.sh install.ps1 README.md docs/index.html tests/test.sh tests/test-windows.ps1; do
        info "  - $f"
    done
    info 'Depois: checksums.sha256, testes, commit, tag e push.'
    exit 0
fi

if [[ -n $dirty ]]; then
    printf '\033[33mAlteracoes nao commitadas que entrarao no commit de release:\033[0m\n'
    printf '%s\n' "$dirty" | sed 's/^/  /'
    if ((!force)); then
        printf 'Continuar e incluir essas alteracoes no commit? [s/N] '
        read -r resp || resp=''
        resp=${resp%$'\r'}
        [[ $resp =~ ^[sSyY]$ ]] || die 'release cancelada. Faça commit antes ou use --force'
    fi
fi
if [[ $branch != 'main' ]] && ((!force)); then
    die "branch atual '$branch' nao e 'main' (use --force)"
fi
if ((tag_exists)); then
    die "a tag v$new_version ja existe"
fi

# --- Atualizacao dos arquivos ------------------------------------------------
step 'Atualizando versoes...'
old_escaped=$(printf '%s' "$current" | sed 's/[.]/\\./g')
for file in yt yt.ps1 install.sh install.ps1 README.md docs/index.html tests/test.sh tests/test-windows.ps1; do
    if [[ ! -f $file ]]; then
        warn "arquivo nao encontrado: $file"
        continue
    fi
    count=$(grep -oE "(^|[^0-9.])${old_escaped}([^0-9.]|\$)" "$file" | wc -l | tr -d ' ')
    if [[ $count == 0 ]]; then
        warn "nenhuma ocorrencia de $current em $file"
        continue
    fi
    tmp=$(mktemp)
    sed -E "s/(^|[^0-9.])${old_escaped}([^0-9.]|\$)/\1${new_version}\2/g" "$file" >"$tmp"
    cat "$tmp" >"$file" # preserva inode/permissao
    rm -f "$tmp"
    printf '  %s: %s ocorrencia(s)\n' "$file" "$count"
done

# --- Checksums ---------------------------------------------------------------
step 'Atualizando checksums...'
hash_tool=''
if command -v sha256sum >/dev/null 2>&1; then
    hash_tool=sha256sum
elif command -v shasum >/dev/null 2>&1; then
    hash_tool=shasum
else
    die 'sha256sum/shasum nao encontrado'
fi

tmp_cs=$(mktemp)
while IFS= read -r line || [[ -n $line ]]; do
    if [[ $line =~ ^([0-9a-fA-F]{64})[[:space:]]+\*?(.+)$ ]]; then
        f=${BASH_REMATCH[2]}
        if [[ -f $f ]]; then
            if [[ $hash_tool == sha256sum ]]; then
                h=$(sha256sum -- "$f" | awk '{print $1}')
            else
                h=$(shasum -a 256 -- "$f" | awk '{print $1}')
            fi
            printf '%s  %s\n' "$h" "$f" >>"$tmp_cs"
            printf '  checksum %s: %s...\n' "$f" "${h:0:12}"
            continue
        fi
    fi
    printf '%s\n' "$line" >>"$tmp_cs"
done <checksums.sha256
cat "$tmp_cs" >checksums.sha256
rm -f "$tmp_cs"

# --- Testes ------------------------------------------------------------------
if ((skip_tests)); then
    printf '\033[33mTestes pulados (--skip-tests).\033[0m\n'
else
    step 'Rodando testes...'
    if command -v pwsh >/dev/null 2>&1; then
        pwsh -NoLogo -NoProfile -File tests/test-windows.ps1 >/dev/null || die 'testes PowerShell falharam'
        ok 'testes PowerShell OK'
    fi
    bash -n yt install.sh tests/test.sh || die 'sintaxe bash falhou'
    ok 'sintaxe bash OK'
    if command -v shellcheck >/dev/null 2>&1; then
        shellcheck yt install.sh tests/test.sh || die 'shellcheck falhou'
        ok 'shellcheck OK'
    else
        printf '  shellcheck ausente (o CI roda no Linux)\n'
    fi
    case "$(uname -s)" in
        Linux|Darwin)
            bash tests/test.sh >/dev/null || die 'testes bash falharam'
            ok 'testes bash OK'
            ;;
        *)
            printf '  suite bash completa fica para o CI Linux (no Windows o python3 e um alias falso)\n'
            ;;
    esac
fi

# --- Commit, tag e push ------------------------------------------------------
step 'Commitando...'
git add -A
git commit -q -m "$commit_message"
commit_hash=$(git rev-parse --short HEAD)
git tag -a "v$new_version" -m "v$new_version"
printf '  commit %s, tag v%s\n' "$commit_hash" "$new_version"

if ((skip_push)); then
    printf '\033[33mPush pulado (--skip-push). A tag foi criada localmente.\033[0m\n'
else
    step 'Enviando main e tag ao GitHub...'
    git push origin main
    git push origin "v$new_version"

    if ((!skip_verify)); then
        step 'Verificando a release publicada...'
        url="https://raw.githubusercontent.com/stack-Error404/yt-downloader-cli/v$new_version/checksums.sha256"
        remote=''
        for _ in 1 2 3 4 5 6; do
            remote=$(curl -fsSL --max-time 20 "$url" 2>/dev/null || true)
            [[ -n $remote ]] && break
            sleep 2
        done
        if [[ -z $remote ]]; then
            warn 'nao foi possivel baixar o checksums da release ainda (propagacao do GitHub). Verifique manualmente.'
        else
            local_yt=$(grep -E '[[:space:]]yt$' checksums.sha256 | awk '{print $1}')
            local_ps1=$(grep -E '[[:space:]]yt\.ps1$' checksums.sha256 | awk '{print $1}')
            remote_yt=$(printf '%s\n' "$remote" | grep -E '[[:space:]]yt$' | awk '{print $1}')
            remote_ps1=$(printf '%s\n' "$remote" | grep -E '[[:space:]]yt\.ps1$' | awk '{print $1}')
            [[ $local_yt == "$remote_yt" ]] || die 'checksum remoto de yt nao confere'
            [[ $local_ps1 == "$remote_ps1" ]] || die 'checksum remoto de yt.ps1 nao confere'
            ok 'release verificada: checksums remotos batem'
        fi
    fi
fi

printf '\n\033[32mRelease v%s publicada com sucesso.\033[0m\n' "$new_version"
printf 'A opcao 11 (Atualizar do GitHub) nos clientes ja consegue instalar a v%s.\n' "$new_version"

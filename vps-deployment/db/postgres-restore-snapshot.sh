#!/usr/bin/env bash
# postgres-restore-snapshot.sh <pasta da foto> [banco ...]
#
# Volta os bancos para uma foto tirada por postgres-snapshot.sh. Sem [banco], volta todos
# os da pasta. A pasta pode ser baixada do bucket se a local não existir mais:
#   aws --endpoint-url <endpoint> s3 cp s3://<bucket>/<prefixo>/snapshots/<pasta>/ <pasta>/ --recursive
#
# Nada é apagado: o banco atual é RENOMEADO para <banco>_antes_volta_<data> (dá para
# conferir ou recuperar algo dele depois) e um banco novo, com o mesmo nome e o mesmo dono,
# é recriado a partir da foto. Apagar os *_antes_volta_* fica para depois de conferir.
#
# Roda como o usuário OS `postgres` (superusuário): o pg_restore precisa recriar cada
# objeto com o dono original — extensões (ex.: vector) são do `postgres` e falham se o
# restore rodar com --no-owner/--role do dono do app.
#
# USO:
#   sudo -u postgres env BACKUP_CONFIG_FILE=/etc/<projeto>/tenant-backup.env \
#     /usr/local/lib/postgres-backup/postgres-restore-snapshot.sh <pasta> [banco ...]
#   Pede para digitar VOLTAR (pular com BACKUP_YES=1).

set -uo pipefail
cd /tmp || exit 1

DIR="${1:-}"
shift || true

if [[ -z "${DIR}" || ! -d "${DIR}" ]]; then
    echo "Uso: $0 <pasta da foto> [banco ...]" >&2
    exit 2
fi
DIR="$(cd "${DIR}" && pwd)"

echo "🔎 Conferindo os arquivos (SHA256SUMS)..."
if ! (cd "${DIR}" && sha256sum --quiet -c SHA256SUMS); then
    echo "❌ Checksum não confere. Os arquivos estão corrompidos — não restaure daqui." >&2
    exit 1
fi

if (( $# > 0 )); then
    DATABASES=("$@")
else
    DATABASES=()
    for file in "${DIR}"/*.dump; do
        DATABASES+=("$(basename "${file}" .dump)")
    done
fi

STAMP="$(date -u +%Y%m%d_%H%M)"

echo
echo "Vai voltar para a foto $(basename "${DIR}"):"
for database in "${DATABASES[@]}"; do
    [[ -f "${DIR}/${database}.dump" ]] || { echo "❌ Não há ${database}.dump na pasta." >&2; exit 1; }
    echo "  • ${database}  (o atual vira ${database}_antes_volta_${STAMP})"
done
echo

if [[ "${BACKUP_YES:-0}" != "1" ]]; then
    read -r -p "Digite VOLTAR para continuar: " answer
    [[ "${answer}" == "VOLTAR" ]] || { echo "Cancelado."; exit 0; }
fi

# Dono do banco: o atual, se existir; senão o que a foto registrou.
owner_for() {
    local database="$1" owner
    owner="$(psql -d postgres -tAc "SELECT r.rolname FROM pg_database d JOIN pg_roles r ON r.oid = d.datdba WHERE d.datname = '${database}'")"
    if [[ -z "${owner}" && -f "${DIR}/conteudo.txt" ]]; then
        owner="$(awk -F'|' -v db="${database}" '$1 == db { print $2 }' "${DIR}/conteudo.txt")"
    fi
    printf '%s' "${owner}"
}

failures=0

for database in "${DATABASES[@]}"; do
    echo
    echo "▸ ${database}"
    owner="$(owner_for "${database}")"
    if [[ -z "${owner}" ]]; then
        echo "  ✖ não sei o dono de ${database} (nem no servidor nem no conteudo.txt)"
        failures=$((failures + 1))
        continue
    fi
    kept="${database}_antes_volta_${STAMP}"

    if psql -d postgres -tAc "SELECT 1 FROM pg_database WHERE datname = '${database}'" | grep -q 1; then
        if ! psql -d postgres -v ON_ERROR_STOP=1 -q <<SQL
ALTER DATABASE "${database}" WITH ALLOW_CONNECTIONS false;
SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '${database}' AND pid <> pg_backend_pid();
ALTER DATABASE "${database}" RENAME TO "${kept}";
ALTER DATABASE "${kept}" WITH ALLOW_CONNECTIONS true;
SQL
        then
            echo "  ✖ não consegui tirar o banco atual do caminho"
            failures=$((failures + 1))
            continue
        fi
        echo "  atual guardado como ${kept}"
    fi

    if ! createdb -O "${owner}" "${database}"; then
        echo "  ✖ createdb falhou"
        failures=$((failures + 1))
        continue
    fi

    if pg_restore -d "${database}" -j 4 --exit-on-error "${DIR}/${database}.dump"; then
        echo "  ✔ restaurado (dono: ${owner})"
    else
        echo "  ✖ pg_restore falhou — o banco de antes continua em ${kept}"
        failures=$((failures + 1))
    fi
done

echo
if (( failures > 0 )); then
    echo "❌ ${failures} banco(s) com erro."
    exit 1
fi

echo "✅ Bancos de volta. Os de antes ficaram como *_antes_volta_${STAMP} (apagar só depois de conferir)."

#!/usr/bin/env bash
# postgres-snapshot.sh [rótulo] — foto COMPLETA de todos os bancos antes de algo arriscado
# (deploy com migration destrutiva, limpeza em massa, upgrade do Postgres).
#
# Diferente dos tiers automáticos: TODAS as tabelas com TODOS os dados (sem
# BACKUP_EXCLUDED_TABLES), mais os roles do servidor. Cada arquivo é conferido com
# pg_restore --list e ganha checksum (SHA256SUMS). Fica em
# <BACKUP_ROOT_DIR>/snapshots/<datetime UTC>-<rótulo>/ e vai para o bucket em
# <BACKUP_S3_PREFIX>/snapshots/ — prefixo que a limpeza automática NÃO toca.
# Apagar uma foto velha é decisão de gente, não do cron.
#
# Voltar: postgres-restore-snapshot.sh <pasta>
#
# USO (no host do banco):
#   sudo -u postgres env BACKUP_CONFIG_FILE=/etc/<projeto>/tenant-backup.env \
#     /usr/local/lib/postgres-backup/postgres-snapshot.sh antes-do-deploy-x
#
# Sai com erro (e NÃO sobe nada) se qualquer banco falhar: nesse caso não faça o deploy.

set -uo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/postgres-backup-lib.sh"

TIER_NAME="snapshot"
LABEL="${1:-manual}"
LABEL="$(printf '%s' "${LABEL}" | tr -c 'A-Za-z0-9_-' '-')"

cd /tmp || exit 1
backup_load_config
backup_require_commands
backup_load_s3_credentials
backup_acquire_lock

STAMP="$(date -u +%Y-%m-%d-%H-%M-%S)"
DIR="${BACKUP_ROOT_DIR}/snapshots/${STAMP}-${LABEL}"
mkdir -p "${DIR}" || backup_die "IMPOSSÍVEL CRIAR ${DIR}"

backup_discover_databases

echo "Pasta:  ${DIR}"
echo "Bancos: ${DATABASES[*]}"

failures=0

if ! pg_dumpall --globals-only --no-role-passwords > "${DIR}/globals.sql" 2>> "${DIR}/erros.log"; then
    echo "  ✖ roles (pg_dumpall --globals-only) falhou"
    failures=$((failures + 1))
fi

for database in "${DATABASES[@]}"; do
    file="${DIR}/${database}.dump"
    started="$(date +%s)"

    if ! "${PG_DUMP}" -d "${database}" -Fc -Z 6 -f "${file}" 2>> "${DIR}/erros.log"; then
        echo "  ✖ ${database}: pg_dump falhou"
        failures=$((failures + 1))
        continue
    fi

    entries="$("${PG_RESTORE}" --list "${file}" 2>> "${DIR}/erros.log" | grep -c "TABLE DATA")"
    if [[ "${entries:-0}" -eq 0 ]]; then
        echo "  ✖ ${database}: arquivo ilegível ou sem nenhuma tabela"
        failures=$((failures + 1))
        continue
    fi

    rows="$("${PSQL}" -d "${database}" -tAc "SELECT COALESCE(SUM(n_live_tup), 0) FROM pg_stat_user_tables")"
    owner="$("${PSQL}" -d postgres -tAc "SELECT r.rolname FROM pg_database d JOIN pg_roles r ON r.oid = d.datdba WHERE d.datname = '${database}'")"
    echo "${database}|${owner}|${entries}|${rows}" >> "${DIR}/conteudo.txt"
    echo "  ✔ ${database}: $(du -h "${file}" | cut -f1), ${entries} tabelas, ~${rows} linhas, $(( $(date +%s) - started ))s"
done

(cd "${DIR}" && sha256sum ./*.dump globals.sql > SHA256SUMS)

if (( failures > 0 )); then
    echo "❌ ${failures} falha(s). Ver ${DIR}/erros.log. NÃO siga com o deploy."
    exit 1
fi

cat > "${DIR}/LEIA-ME.txt" <<EOF
Foto completa dos bancos tirada em ${STAMP} UTC (rótulo: ${LABEL}).
Bancos e donos: conteudo.txt (banco|dono|tabelas|linhas).

Para voltar TODOS os bancos para esta foto (no host do banco):
  sudo -u postgres env BACKUP_CONFIG_FILE=${BACKUP_CONFIG_FILE} \\
    ${SCRIPT_DIR}/postgres-restore-snapshot.sh ${DIR}
Só um banco: acrescente o nome do banco no fim.

Se o deploy mudou o app, volte a versão do app ANTES de voltar os bancos.
Nada é apagado na volta: o banco atual fica como <banco>_antes_volta_<data>.
EOF

remote="s3://${BACKUP_S3_BUCKET}/${BACKUP_S3_PREFIX}/snapshots/$(basename "${DIR}")/"
if backup_s3 cp "${DIR}" "${remote}" --recursive --only-show-errors 2>> "${DIR}/erros.log"; then
    echo "☁️  Cópia no bucket: ${remote}"
else
    echo "⚠️  Upload falhou — a cópia local em ${DIR} está boa, mas só ela existe."
    exit 1
fi

backup_log "Foto ${DIR} ($(du -sh "${DIR}" | cut -f1), ${#DATABASES[@]} bancos)"
echo "✅ Foto completa em ${DIR} ($(du -sh "${DIR}" | cut -f1))"

#!/usr/bin/env bash
# postgres-backup-full.sh — tier COMPLETO (padrão: a cada 6 h, guarda 7 dias).
#
# Estrutura + dados de cada banco. As tabelas de BACKUP_EXCLUDED_TABLES entram só com a
# estrutura (--exclude-table-data): as efêmeras do framework (cache/sessão/fila) e, se o
# projeto quiser, tabelas grandes que dá para buscar de novo na origem (ex.: vendas e
# produtos importados de um ERP). Percorre TODOS os bancos dos donos configurados:
# landlord + cada tenant, descobertos automaticamente.
#
# Roda como usuário OS `postgres` (peer auth: sem login/senha no script).
#
# USO:
#   BACKUP_CONFIG_FILE=/etc/<projeto>/tenant-backup.env postgres-backup-full.sh [banco]
#   [banco] opcional: roda só nesse banco (teste / reprocessamento); não faz limpeza.
#   BACKUP_DRY_RUN=1 mostra o que faria (dump e limpeza) sem gravar nem apagar nada.
#
# RESTORE:
#   createdb -O <dono> <banco_novo>
#   pg_restore -d <banco_novo> <datetime>.dump               # banco inteiro
#   pg_restore -d <banco> --data-only -t <tabela> <datetime>.dump   # uma tabela só

set -uo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/postgres-backup-lib.sh"

TIER_NAME="full"

dump_args_for_db() {
    local excluded=() table

    read -ra excluded <<< "$(backup_split_list "${BACKUP_EXCLUDED_TABLES}")"

    # Sempre imprime algo: todo banco entra no tier completo. Tabela que não existe no
    # banco não é erro para o --exclude-table-data.
    echo "--no-sync"
    for table in "${excluded[@]}"; do
        echo "--exclude-table-data=public.${table}"
    done
}

backup_load_config
TIER_RETENTION_MINUTES=$(( ${BACKUP_FULL_RETENTION_DAYS:-7} * 24 * 60 ))

run_backup_tier "${1:-}"

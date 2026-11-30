#!/usr/bin/env bash
# postgres-backup-hot.sh — tier RÁPIDO (padrão: a cada 10 min, guarda 12 h).
#
# Só os DADOS das tabelas "quentes" do domínio (BACKUP_HOT_TABLES), as que mudam o tempo
# todo e doem quando se perdem. Percorre TODOS os bancos dos donos configurados — landlord
# + cada tenant — descobrindo banco novo sozinho quando um cliente novo chega. Banco sem
# nenhuma das tabelas (o landlord, normalmente) é pulado.
#
# Só dados (--data-only): a estrutura vem do tier completo ou das migrations do app.
#
# Roda como usuário OS `postgres` (peer auth: sem login/senha no script; `postgres` é
# superuser e conecta em qualquer banco local).
#
# USO:
#   BACKUP_CONFIG_FILE=/etc/<projeto>/tenant-backup.env postgres-backup-hot.sh [banco]
#   [banco] opcional: roda só nesse banco (teste / reprocessamento); não faz limpeza.
#   BACKUP_DRY_RUN=1 mostra o que faria (dump e limpeza) sem gravar nem apagar nada.
#
# RESTORE (dados por cima de um banco que já tem a estrutura):
#   pg_restore -d "<banco>" --data-only --disable-triggers [-t <tabela>] <datetime>.dump
#   Tabelas com dado: esvaziar antes (TRUNCATE) ou restaurar num banco novo e copiar.

set -uo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/postgres-backup-lib.sh"

TIER_NAME="hot"

# Interseção entre as tabelas quentes configuradas e as que existem de fato no banco.
dump_args_for_db() {
    local database="$1"
    local wanted=() existing=() w e found=0

    read -ra wanted <<< "$(backup_split_list "${BACKUP_HOT_TABLES}")"
    mapfile -t existing < <(backup_existing_tables "${database}")

    for w in "${wanted[@]}"; do
        for e in "${existing[@]}"; do
            if [[ "${w}" == "${e}" ]]; then
                (( found == 0 )) && echo "--data-only"
                echo "--table=public.${w}"
                found=1
                break
            fi
        done
    done
}

backup_load_config
TIER_RETENTION_MINUTES=$(( ${BACKUP_HOT_RETENTION_HOURS:-12} * 60 ))

if [[ -z "${BACKUP_HOT_TABLES}" ]]; then
    backup_log "BACKUP_HOT_TABLES vazio — tier rápido desativado (só o tier completo roda). Saindo."
    exit 0
fi

run_backup_tier "${1:-}"

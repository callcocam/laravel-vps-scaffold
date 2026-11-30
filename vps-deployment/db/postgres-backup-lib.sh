#!/usr/bin/env bash
# postgres-backup-lib.sh — mecanismo compartilhado dos tiers de backup banco-a-banco.
#
# OPÇÃO ALTERNATIVA do scaffold: só use isto se o projeto adotou multitenancy com
# UM BANCO POSTGRES POR TENANT. O fluxo padrão (conexão única) continua sendo
# automation/backup-db.sh + install-backup-cron.sh.
#
# Sourced por postgres-backup-hot.sh, postgres-backup-full.sh e postgres-snapshot.sh —
# não roda sozinho.
#
# Contrato do chamador (definir ANTES de chamar run_backup_tier):
#   TIER_NAME                    rótulo do tier (hot | full) — usado em paths e logs
#   TIER_RETENTION_MINUTES       idade máxima de um backup (local E no S3)
#   dump_args_for_db <database>  função que imprime, um por linha, os argumentos extras do
#                                pg_dump daquele banco; nada impresso = banco pulado
#
# Formato: UM arquivo por banco por rodada, `<YYYY-mm-dd-HH-MM-SS UTC>.dump` (pg_dump -Fc).
# Um pg_dump só por banco é muito mais rápido que um por tabela, e o -Fc continua deixando
# restaurar uma tabela só: `pg_restore -d <banco> -t <tabela> <arquivo>.dump`.

set -uo pipefail

# Tabelas efêmeras do framework Laravel — sem valor de restore (cache/sessão/fila
# expiram sozinhas). Default do scaffold, sobrescrevível via BACKUP_EXCLUDED_TABLES.
# No tier completo elas entram só com a ESTRUTURA (--exclude-table-data): o restore
# devolve um banco que o app abre, sem recriar tabela à mão. `migrations` NÃO está aqui:
# sem os dados dela, o app restaurado tentaria rodar todas as migrations de novo.
BACKUP_DEFAULT_EXCLUDED_TABLES="cache,cache_locks,sessions,jobs,job_batches,failed_jobs,password_reset_tokens"

# Converte lista separada por vírgula e/ou espaço em palavras (para `read -ra`).
backup_split_list() {
    printf '%s' "${1:-}" | tr ',' ' '
}

# Só no arquivo de log: rodando pelo cron, qualquer saída vira e-mail/ruído. No terminal
# (teste manual) também mostra na tela.
backup_log() {
    local line
    line="$(date -u +%Y/%m/%d\ %X) - $*"
    printf '%s\n' "${line}" >> "${LOG_FILE}"
    [[ -t 1 ]] && printf '%s\n' "${line}"
    return 0
}

backup_die() {
    if [[ -n "${LOG_FILE:-}" ]]; then
        backup_log "$*"
    fi
    echo "$*" >&2
    exit 1
}

backup_load_config() {
    BACKUP_CONFIG_FILE="${BACKUP_CONFIG_FILE:-/etc/postgres-backup/tenant-backup.env}"

    if [[ ! -f "${BACKUP_CONFIG_FILE}" ]]; then
        echo "ARQUIVO DE CONFIG NÃO ENCONTRADO: ${BACKUP_CONFIG_FILE} — ABORTANDO" >&2
        exit 1
    fi
    # shellcheck disable=SC1090
    source "${BACKUP_CONFIG_FILE}"

    BACKUP_ROOT_DIR="${BACKUP_ROOT_DIR:-/opt/backups}"
    BACKUP_LOG_DIR="${BACKUP_LOG_DIR:-/var/log/postgres-backup}"
    BACKUP_S3_PREFIX="${BACKUP_S3_PREFIX:-db-backups}"
    BACKUP_EXCLUDED_TABLES="${BACKUP_EXCLUDED_TABLES:-${BACKUP_DEFAULT_EXCLUDED_TABLES}}"
    BACKUP_HOT_TABLES="${BACKUP_HOT_TABLES:-}"
    BACKUP_DRY_RUN="${BACKUP_DRY_RUN:-0}"

    DEST_DIR="${BACKUP_ROOT_DIR}/postgres-${TIER_NAME}"
    LOG_FILE="${BACKUP_LOG_DIR}/postgres-backup-${TIER_NAME}.log"
    LOCK_FILE="${BACKUP_LOCK_DIR:-/tmp}/postgres-backup-${TIER_NAME}.lock"
    TIER_S3_PREFIX="${BACKUP_S3_PREFIX}/${TIER_NAME}"

    mkdir -p "${BACKUP_LOG_DIR}" 2>/dev/null || {
        echo "IMPOSSÍVEL CRIAR O DIRETÓRIO DE LOG: ${BACKUP_LOG_DIR} — ABORTANDO" >&2
        exit 1
    }
    mkdir -p "${DEST_DIR}" 2>/dev/null || backup_die "IMPOSSÍVEL CRIAR O DIRETÓRIO DE DESTINO: ${DEST_DIR} — ABORTANDO"

    if [[ -z "${BACKUP_DB_OWNERS:-}" ]]; then
        backup_die "BACKUP_DB_OWNERS vazio em ${BACKUP_CONFIG_FILE} — sem donos não há como descobrir os bancos. ABORTANDO"
    fi
}

backup_require_commands() {
    PG_DUMP="$(command -v pg_dump || true)"
    PG_RESTORE="$(command -v pg_restore || true)"
    PSQL="$(command -v psql || true)"
    AWS="$(command -v aws || true)"
    FLOCK="$(command -v flock || true)"

    local name
    for name in PG_DUMP PG_RESTORE PSQL AWS FLOCK; do
        [[ -z "${!name}" ]] && backup_die "COMANDO OBRIGATÓRIO AUSENTE (${name}) — ABORTANDO"
    done
}

# Credenciais S3 num arquivo separado do config — nunca hardcoded aqui.
# Precisa ser legível pelo usuário OS que roda o backup (tipicamente `postgres`),
# por isso NÃO pode ficar em /root (modo 700 bloqueia até o `cd` de outros usuários).
backup_load_s3_credentials() {
    local creds="${BACKUP_S3_CREDENTIALS_FILE:-}"

    if [[ -n "${creds}" ]]; then
        [[ -f "${creds}" ]] || backup_die "ARQUIVO DE CREDENCIAIS NÃO ENCONTRADO: ${creds} — ABORTANDO"
        [[ -r "${creds}" ]] || backup_die "SEM PERMISSÃO DE LEITURA EM ${creds} (rodando como $(id -un)) — ABORTANDO"
        # shellcheck disable=SC1090
        source "${creds}"
    fi

    BACKUP_S3_REGION="${BACKUP_S3_REGION:-us-east-1}"

    local var
    for var in BACKUP_S3_ENDPOINT BACKUP_S3_BUCKET BACKUP_S3_ACCESS_KEY_ID BACKUP_S3_SECRET_ACCESS_KEY; do
        [[ -z "${!var:-}" ]] && backup_die "${var} ausente (config ou ${creds:-<sem arquivo de credenciais>}) — ABORTANDO"
    done

    export AWS_ACCESS_KEY_ID="${BACKUP_S3_ACCESS_KEY_ID}"
    export AWS_SECRET_ACCESS_KEY="${BACKUP_S3_SECRET_ACCESS_KEY}"
    export AWS_DEFAULT_REGION="${BACKUP_S3_REGION}"
}

backup_s3() {
    "${AWS}" --endpoint-url "${BACKUP_S3_ENDPOINT}" s3 "$@"
}

# flock em vez de contar processos: sobrevive a script morto sem limpar pidfile.
backup_acquire_lock() {
    exec 9>"${LOCK_FILE}" || backup_die "IMPOSSÍVEL ABRIR O LOCK ${LOCK_FILE} — ABORTANDO"
    if ! "${FLOCK}" -n 9; then
        backup_log "O BACKUP '${TIER_NAME}' JÁ ESTÁ RODANDO — ABORTANDO"
        exit 1
    fi
}

# Descobre os bancos pelo DONO, não por lista fixa de tenants: cobre o landlord + cada
# tenant novo sem editar nada, e exclui bancos de outros donos (bancos de teste avulsos,
# `postgres`, templates) sem precisar de lista de exclusão. Fica de fora também banco com
# conexão bloqueada (no meio de um restore) e a cópia guardada por uma volta de foto
# (`<banco>_antes_volta_<data>`, ver postgres-restore-snapshot.sh).
# $1 opcional: restringe a rodada a um único banco (teste ou reprocessamento pontual).
backup_discover_databases() {
    local only_db="${1:-}"
    local owners=() owners_sql=""

    read -ra owners <<< "$(backup_split_list "${BACKUP_DB_OWNERS}")"
    owners_sql="$(printf "'%s'," "${owners[@]}")"
    owners_sql="${owners_sql%,}"

    local all=()
    mapfile -t all < <("${PSQL}" -d postgres -tAc \
        "SELECT d.datname FROM pg_database d JOIN pg_roles r ON d.datdba = r.oid \
         WHERE r.rolname IN (${owners_sql}) AND NOT d.datistemplate AND d.datallowconn \
           AND d.datname NOT LIKE '%\_antes\_volta\_%' \
         ORDER BY d.datname;" \
        2>> "${LOG_FILE}")

    DATABASES=()
    if [[ -n "${only_db}" ]]; then
        local candidate
        for candidate in "${all[@]}"; do
            [[ "${candidate}" == "${only_db}" ]] && DATABASES+=("${candidate}")
        done
        if (( ${#DATABASES[@]} == 0 )); then
            backup_die "Banco '${only_db}' não encontrado entre os donos (${BACKUP_DB_OWNERS}) — ABORTANDO"
        fi
    else
        DATABASES=("${all[@]}")
    fi

    if (( ${#DATABASES[@]} == 0 )); then
        backup_die "NENHUM BANCO ENCONTRADO PARA OS DONOS (${BACKUP_DB_OWNERS}) — ABORTANDO"
    fi
}

# Tabelas que existem de fato no banco (schema public). A interseção com essa lista
# evita erro de "tabela não existe" quando o landlord não tem as tabelas de negócio.
backup_existing_tables() {
    "${PSQL}" -d "$1" -tAc \
        "SELECT tablename FROM pg_catalog.pg_tables WHERE schemaname='public' ORDER BY tablename;" \
        2>> "${LOG_FILE}"
}

# Um pg_dump por banco, conferido com pg_restore --list antes de subir: arquivo que o
# pg_restore não lê não é backup.
backup_database() {
    local database="$1" datetime="$2"
    local args=()
    mapfile -t args < <(dump_args_for_db "${database}")

    if (( ${#args[@]} == 0 )); then
        return 0
    fi

    if [[ "${BACKUP_DRY_RUN}" == "1" ]]; then
        backup_log "[${database}] (dry-run) pg_dump -Fc ${args[*]}"
        return 0
    fi

    local dir="${DEST_DIR}/${database}"
    local file="${dir}/${datetime}.dump"
    local started
    started="$(date +%s)"
    mkdir -p "${dir}" || { backup_log "[${database}] FALHA ao criar ${dir}"; return 1; }

    if ! "${PG_DUMP}" -d "${database}" -Fc -Z 6 "${args[@]}" -f "${file}" 2>> "${LOG_FILE}"; then
        backup_log "[${database}] FALHA no pg_dump"
        rm -f "${file}"
        return 1
    fi

    if ! "${PG_RESTORE}" --list "${file}" > /dev/null 2>> "${LOG_FILE}"; then
        backup_log "[${database}] ARQUIVO ILEGÍVEL pelo pg_restore — não sobe"
        rm -f "${file}"
        return 1
    fi

    local remote="s3://${BACKUP_S3_BUCKET}/${TIER_S3_PREFIX}/${database}/${datetime}.dump"
    if ! backup_s3 cp "${file}" "${remote}" --only-show-errors 2>> "${LOG_FILE}"; then
        backup_log "[${database}] FALHA no upload para o S3 (cópia local em ${file})"
        return 1
    fi

    backup_log "[${database}] OK $(du -h "${file}" | cut -f1) em $(( $(date +%s) - started ))s"
    return 0
}

# Retenção POR IDADE (não por contagem): o que passou de TIER_RETENTION_MINUTES sai, local
# e no bucket — inclusive de banco que já não existe (cliente removido, banco renomeado).
# Com retenção por contagem por banco, o backup de um banco que sumiu ficava para sempre.
# O backup mais novo de cada banco VIVO nunca sai, mesmo velho: se o tier parar de rodar,
# a limpeza não apaga o último backup que sobrou.
backup_rotate() {
    local cutoff
    cutoff="$(date -u -d "-${TIER_RETENTION_MINUTES} minutes" +%Y-%m-%d-%H-%M-%S)"

    declare -A live=() newest=()
    local database
    for database in "${ALL_DATABASES[@]}"; do
        live["${database}"]=1
    done

    # Inventário remoto: <prefixo>/<tier>/<banco>/<datetime>.<ext>
    local keys=() key rest stem
    mapfile -t keys < <(backup_s3 ls "s3://${BACKUP_S3_BUCKET}/${TIER_S3_PREFIX}/" --recursive 2>> "${LOG_FILE}" | awk '{print $4}')

    for key in "${keys[@]}"; do
        [[ -z "${key}" ]] && continue
        rest="${key#"${TIER_S3_PREFIX}/"}"
        database="${rest%%/*}"
        stem="$(basename "${rest}")"
        stem="${stem%%.*}"
        if [[ -z "${newest[${database}]:-}" || "${stem}" > "${newest[${database}]}" ]]; then
            newest["${database}"]="${stem}"
        fi
    done

    local removed=0
    for key in "${keys[@]}"; do
        [[ -z "${key}" ]] && continue
        rest="${key#"${TIER_S3_PREFIX}/"}"
        database="${rest%%/*}"
        stem="$(basename "${rest}")"
        stem="${stem%%.*}"

        [[ "${stem}" < "${cutoff}" ]] || continue
        [[ -n "${live[${database}]:-}" && "${stem}" == "${newest[${database}]:-}" ]] && continue

        if [[ "${BACKUP_DRY_RUN}" == "1" ]]; then
            backup_log "(dry-run) apagaria s3://${BACKUP_S3_BUCKET}/${key}"
        else
            backup_s3 rm "s3://${BACKUP_S3_BUCKET}/${key}" --only-show-errors 2>> "${LOG_FILE}"
        fi
        removed=$((removed + 1))
    done

    # Local: mesma regra, olhando o nome do arquivo.
    local file
    while IFS= read -r file; do
        database="$(basename "$(dirname "${file}")")"
        stem="$(basename "${file}")"
        stem="${stem%%.*}"
        [[ "${stem}" < "${cutoff}" ]] || continue
        [[ -n "${live[${database}]:-}" && "${stem}" == "${newest[${database}]:-}" ]] && continue
        [[ "${BACKUP_DRY_RUN}" == "1" ]] || rm -f "${file}"
    done < <(find "${DEST_DIR}" -mindepth 2 -maxdepth 2 -type f \( -name '*.dump' -o -name '*.tar.gz' \))
    find "${DEST_DIR}" -mindepth 1 -maxdepth 1 -type d -empty -delete 2>/dev/null

    backup_log "Limpeza: ${removed} arquivo(s) no bucket com mais de ${TIER_RETENTION_MINUTES} min"
}

run_backup_tier() {
    local only_db="${1:-}"

    # O cron do usuário postgres pode começar num diretório que ele não lê (ex.: via sudo
    # a partir de /root) — o find e o pg_dump reclamam do cwd.
    cd /tmp || exit 1
    backup_require_commands
    backup_load_s3_credentials
    backup_acquire_lock

    backup_log "=================================================================="
    backup_log "tier '${TIER_NAME}' iniciando (retenção: ${TIER_RETENTION_MINUTES} min)"

    local start
    start="$(date +%s)"

    backup_discover_databases
    ALL_DATABASES=("${DATABASES[@]}")
    [[ -n "${only_db}" ]] && backup_discover_databases "${only_db}"

    local datetime overall=0 database
    datetime="$(date -u +%Y-%m-%d-%H-%M-%S)"

    for database in "${DATABASES[@]}"; do
        backup_database "${database}" "${datetime}" || overall=1
    done

    # Rodada pontual (um banco só) não limpa: é teste, não a rotina.
    if [[ -z "${only_db}" ]]; then
        backup_rotate
    fi

    backup_log "Rodada '${TIER_NAME}' completa em $(( $(date +%s) - start ))s (bancos: ${#DATABASES[@]}, status: ${overall})"

    return "${overall}"
}

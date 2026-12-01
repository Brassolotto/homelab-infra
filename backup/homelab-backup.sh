#!/usr/bin/env bash
# Backup do homelab: exporta os bancos e copia para um repositório local e outro no R2.
# Uso: homelab-backup run | check | ping | restic <local|r2> <args...>
set -uo pipefail
umask 077

CONF="${HB_CONF:-/etc/homelab-backup/backup.env}"
[[ -r "$CONF" ]] || { echo "ERRO: configuração não encontrada ou sem permissão: $CONF (use sudo)" >&2; exit 2; }
# shellcheck source=/dev/null
source "$CONF"
export RESTIC_PASSWORD_FILE AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_DEFAULT_REGION

# limites em segundos: comando travado vira falha em vez de parar os backups
: "${DUMP_TIMEOUT:=900}"
: "${COPY_TIMEOUT:=10800}"
limite() { timeout -k 30 "$@"; }

FALHAS=0
erro() { echo "ERRO: $*" >&2; FALHAS=$((FALHAS + 1)); }
log() { echo "$(date '+%F %T') $*"; }

repo_de() {
  case "$1" in
    local) echo "$LOCAL_REPO" ;;
    r2) echo "$R2_REPO" ;;
    *) return 1 ;;
  esac
}

avisar() { # up|down mensagem
  if [[ -z "${KUMA_PUSH_URL:-}" ]]; then
    log "aviso: URL push do Uptime Kuma não configurada, nenhum aviso enviado"
    return 0
  fi
  # KUMA_CURL_OPTS vai sem aspas de propósito: são várias opções
  # shellcheck disable=SC2086
  local resposta
  # shellcheck disable=SC2086
  resposta="$(curl -fsS -m 30 --retry 3 --retry-delay 10 --retry-all-errors \
    ${KUMA_CURL_OPTS:-} "${KUMA_PUSH_URL%%\?*}?status=$1&msg=$2")" || return 1
  # um redirecionamento também sai com 0: só vale se o Kuma confirmar
  [[ "$resposta" == *'"ok":true'* ]]
}

travar() { # opções do flock
  exec 9>"$LOCK_FILE"
  flock "$@" 9 || { echo "ERRO: outra execução do backup está em execução" >&2; exit 3; }
}

exportar() { # nome-do-arquivo comando...
  local destino="$DUMP_DIR/$1"
  shift
  if "$@" >"$destino.tmp"; then
    mv "$destino.tmp" "$destino"
  else
    rm -f "$destino.tmp"
    return 1
  fi
}

exportar_bancos() {
  local item nome usuario origem destino
  mkdir -p "$DUMP_DIR"
  rm -f "$DUMP_DIR"/*.sql "$DUMP_DIR"/*.sqlite3 "$DUMP_DIR"/*.tmp

  for item in $PG_DUMPS; do
    nome="${item%%:*}"
    usuario="${item#*:}"
    log "exportando Postgres: $nome"
    if [[ -n "$usuario" ]]; then
      exportar "$nome.sql" limite "$DUMP_TIMEOUT" docker exec "$nome" pg_dumpall -U "$usuario"
    else
      exportar "$nome.sql" limite "$DUMP_TIMEOUT" docker exec "$nome" sh -c 'pg_dumpall -U "$POSTGRES_USER"'
    fi || erro "exportação do Postgres no container $nome"
  done

  for item in $SQLITE_DBS; do
    nome="${item%%:*}"
    origem="$APPS_DIR/${item#*:}"
    destino="$DUMP_DIR/$nome.sqlite3"
    log "copiando SQLite: $nome"
    # sem este teste o sqlite3 criaria um banco vazio e a falha passaria batida
    if [[ ! -f "$origem" ]]; then
      erro "banco SQLite de $nome não encontrado: $origem"
    # VACUUM INTO lê numa transação só; o .backup recomeça a cada escrita do app
    elif ! limite "$DUMP_TIMEOUT" sqlite3 -cmd ".timeout 30000" "$origem" "VACUUM INTO '$destino'"; then
      rm -f "$destino"
      erro "cópia do SQLite de $nome"
    elif [[ "$(limite "$DUMP_TIMEOUT" sqlite3 "$destino" "PRAGMA quick_check")" != ok ]]; then
      rm -f "$destino"
      erro "a cópia do SQLite de $nome não passou na verificação"
    fi
  done
}

copiar() {
  local caminho item nome repo rc
  local caminhos=() exclusoes=()

  for caminho in "$APPS_DIR" ${EXTRA_PATHS:-} "$DUMP_DIR"; do
    if [[ -e "$caminho" ]]; then
      caminhos+=("$caminho")
    else
      erro "caminho não existe: $caminho"
    fi
  done

  for item in filebrowser/files ollama/data monitoring/data/prometheus infra/pgdata paperless/pgdata; do
    exclusoes+=("--exclude=$APPS_DIR/$item")
  done
  # os bancos vivos ficam de fora: vão as cópias consistentes
  for item in $SQLITE_DBS; do
    exclusoes+=("--exclude=$APPS_DIR/${item#*:}*")
  done

  for nome in local r2; do
    repo="$(repo_de "$nome")"
    log "copiando para o repositório $nome"
    # remove apenas travas órfãs (ex.: queda de energia no meio de um backup)
    limite "$COPY_TIMEOUT" restic -r "$repo" unlock || erro "restic unlock no repositório $nome"
    limite "$COPY_TIMEOUT" restic -r "$repo" backup "${exclusoes[@]}" "${caminhos[@]}"
    rc=$?
    if [[ $rc -ne 0 ]]; then
      erro "restic backup no repositório $nome (código $rc)"
      continue
    fi
    limite "$COPY_TIMEOUT" restic -r "$repo" forget --keep-daily 7 --keep-weekly 4 --keep-monthly 6 --prune ||
      erro "retenção no repositório $nome"
  done
}

executar() {
  travar -n
  exportar_bancos
  copiar
  if [[ $FALHAS -eq 0 ]]; then
    avisar up ok || { erro "não foi possível avisar o Uptime Kuma"; exit 1; }
    log "backup concluído com sucesso"
  else
    avisar down falha || erro "não foi possível avisar o Uptime Kuma"
    log "backup FALHOU: $FALHAS erro(s)"
    exit 1
  fi
}

verificar() {
  local nome
  travar -w 7200
  for nome in local r2; do
    log "verificando o repositório $nome"
    limite "$COPY_TIMEOUT" restic -r "$(repo_de "$nome")" check || erro "restic check no repositório $nome"
  done
  if [[ $FALHAS -ne 0 ]]; then
    avisar down verificacao-falhou || erro "não foi possível avisar o Uptime Kuma"
    exit 1
  fi
  log "verificação concluída com sucesso"
}

case "${1:-}" in
  run) executar ;;
  check) verificar ;;
  ping)
    [[ -n "${KUMA_PUSH_URL:-}" ]] || { echo "ERRO: URL push do Uptime Kuma não configurada" >&2; exit 1; }
    avisar up ok || { echo "ERRO: o Uptime Kuma não confirmou o aviso" >&2; exit 1; }
    echo "Uptime Kuma confirmou o aviso"
    ;;
  restic)
    repo="$(repo_de "${2:-}")" || { echo "uso: homelab-backup restic <local|r2> <args...>" >&2; exit 2; }
    shift 2
    exec restic -r "$repo" "$@"
    ;;
  *)
    echo "uso: homelab-backup run | check | ping | restic <local|r2> <args...>" >&2
    exit 2
    ;;
esac

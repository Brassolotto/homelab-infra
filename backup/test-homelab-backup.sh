#!/usr/bin/env bash
# Testes do homelab-backup.sh com docker, restic, sqlite3 e curl simulados.
# Não precisa de root: tudo acontece dentro de um diretório temporário.
SCRIPT="$(cd "$(dirname "$0")" && pwd)/homelab-backup.sh"

setup() {
  T="$(mktemp -d)"
  CALLS="$T/calls.log"; : >"$CALLS"
  mkdir -p "$T/bin" "$T/apps/vaultwarden/data" "$T/apps/uptime-kuma/data" "$T/etc"
  : >"$T/apps/vaultwarden/data/db.sqlite3"
  : >"$T/apps/uptime-kuma/data/kuma.db"
  echo senha >"$T/restic.pass"

  cat >"$T/bin/docker" <<'EOF'
#!/usr/bin/env bash
echo "docker $*" >>"$CALLS"
if [[ -n "${HANG_CONTAINER:-}" && "$2" == "$HANG_CONTAINER" ]]; then exec sleep 20; fi
if [[ -n "${FAIL_CONTAINER:-}" && "$2" == "$FAIL_CONTAINER" ]]; then echo "parcial"; exit 1; fi
echo "dump completo"
EOF
  cat >"$T/bin/restic" <<'EOF'
#!/usr/bin/env bash
echo "restic $*" >>"$CALLS"
repo="$2"; cmd="$3"
if [[ -n "${FAIL_REPO:-}" && "$repo" == "$FAIL_REPO" && "$cmd" == "${FAIL_CMD:-backup}" ]]; then
  exit "${FAIL_CODE:-1}"
fi
EOF
  cat >"$T/bin/sqlite3" <<'EOF'
#!/usr/bin/env bash
echo "sqlite3 $*" >>"$CALLS"
sql="${!#}"
case "$sql" in
  *"PRAGMA quick_check"*) echo "${QUICK_CHECK:-ok}" ;;
  *"VACUUM INTO"*) dest="${sql#*\'}"; echo copia >"${dest%\'*}" ;;
  *) exit 1 ;;
esac
EOF
  cat >"$T/bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >>"$CALLS"
resposta='{"ok":true}'
echo "${CURL_BODY:-$resposta}"
EOF
  chmod +x "$T/bin/"*

  cat >"$T/backup.env" <<EOF
APPS_DIR="$T/apps"
EXTRA_PATHS="$T/etc"
DUMP_DIR="$T/dumps"
LOCK_FILE="$T/lock"
LOCAL_REPO="repo-local"
R2_REPO="repo-r2"
RESTIC_PASSWORD_FILE="$T/restic.pass"
AWS_ACCESS_KEY_ID="id"
AWS_SECRET_ACCESS_KEY="chave"
AWS_DEFAULT_REGION="auto"
PG_DUMPS="postgres:admin paperless-db:"
SQLITE_DBS="vaultwarden:vaultwarden/data/db.sqlite3 uptime-kuma:uptime-kuma/data/kuma.db"
KUMA_PUSH_URL="https://kuma.exemplo/api/push/abc?status=up&msg=OK&ping="
KUMA_CURL_OPTS=""
EOF
}

run_script() { # subcomando...
  OUT="$(CALLS="$CALLS" PATH="$T/bin:$PATH" HB_CONF="$T/backup.env" bash "$SCRIPT" "$@" 2>&1)"
  RC=$?
}

fail() { echo "  falhou: $*"; echo "  saída: $OUT"; sed 's/^/  chamada: /' "$CALLS"; exit 1; }
has() { grep -qF -- "$1" "$CALLS" || fail "esperava a chamada: $1"; }
hasnt() { ! grep -qF -- "$1" "$CALLS" || fail "não esperava a chamada: $1"; }
count() { local n; n=$(grep -cF -- "$1" "$CALLS"); [[ $n -eq $2 ]] || fail "esperava $2x '$1', veio $n"; }
rc_ok() { [[ $RC -eq 0 ]] || fail "saída $RC, esperava 0"; }
rc_err() { [[ $RC -ne 0 ]] || fail "saída 0, esperava erro"; }

test_sucesso() {
  run_script run; rc_ok
  has "restic -r repo-local backup"
  has "restic -r repo-r2 backup"
  has "restic -r repo-local forget --keep-daily 7 --keep-weekly 4 --keep-monthly 6 --prune"
  has "restic -r repo-r2 forget --keep-daily 7 --keep-weekly 4 --keep-monthly 6 --prune"
  count "status=up" 1
  hasnt "status=down"
  has "https://kuma.exemplo/api/push/abc?status=up&msg=ok"
  local p
  for p in filebrowser/files ollama/data monitoring/data/prometheus infra/pgdata paperless/pgdata \
    'vaultwarden/data/db.sqlite3*' 'uptime-kuma/data/kuma.db*'; do
    has "--exclude=$T/apps/$p"
  done
  has "docker exec postgres pg_dumpall -U admin"
  [[ -s "$T/dumps/postgres.sql" && -s "$T/dumps/paperless-db.sql" ]] || fail "faltam exportações SQL"
  [[ -s "$T/dumps/vaultwarden.sqlite3" && -s "$T/dumps/uptime-kuma.sqlite3" ]] || fail "faltam cópias SQLite"
}

test_r2_falha() {
  export FAIL_REPO=repo-r2
  run_script run; rc_err
  has "restic -r repo-local backup"
  has "restic -r repo-local forget"
  hasnt "restic -r repo-r2 forget"
  hasnt "status=up"
  count "status=down" 1
}

test_dump_falha() {
  export FAIL_CONTAINER=postgres
  mkdir -p "$T/dumps"; echo antigo >"$T/dumps/postgres.sql"
  run_script run; rc_err
  [[ ! -e "$T/dumps/postgres.sql" && ! -e "$T/dumps/postgres.sql.tmp" ]] || fail "sobrou exportação de postgres"
  [[ "$OUT" == *"ERRO:"*"postgres"* ]] || fail "mensagem não cita postgres"
  has "restic -r repo-local backup"
  hasnt "status=up"
}

test_restic_codigo_3() {
  export FAIL_REPO=repo-local FAIL_CODE=3
  run_script run; rc_err
  has "restic -r repo-local backup"
  hasnt "restic -r repo-local forget"
  hasnt "status=up"
  count "status=down" 1
}

test_caminho_ausente() {
  rmdir "$T/etc"
  run_script run; rc_err
  [[ "$OUT" == *"ERRO:"*"$T/etc"* ]] || fail "mensagem não cita o caminho ausente"
  has "restic -r repo-local backup"
  hasnt "status=up"
  count "status=down" 1
}

test_sqlite_ausente() {
  # sqlite3 criaria um banco vazio no lugar do que sumiu
  rm "$T/apps/vaultwarden/data/db.sqlite3"
  run_script run; rc_err
  [[ ! -e "$T/dumps/vaultwarden.sqlite3" ]] || fail "gerou cópia de banco inexistente"
  [[ "$OUT" == *"ERRO:"*"vaultwarden"* ]] || fail "mensagem não cita vaultwarden"
  hasnt "status=up"
  count "status=down" 1
}

test_ja_em_execucao() {
  exec 7>"$T/lock"; flock -n 7 || fail "teste não conseguiu o lock"
  run_script run; rc_err
  exec 7>&-
  [[ "$OUT" == *"em execução"* ]] || fail "mensagem não explica o lock"
  [[ ! -s "$CALLS" ]] || fail "houve chamadas com o lock ocupado"
}

test_check_falha() {
  export FAIL_REPO=repo-r2 FAIL_CMD=check
  run_script check; rc_err
  has "restic -r repo-local check"
  count "status=down" 1
  hasnt "status=up"
}

test_check_ok_nao_avisa() {
  run_script check; rc_ok
  hasnt "curl"
}

test_passagem_restic() {
  run_script restic r2 snapshots --compact; rc_ok
  has "restic -r repo-r2 snapshots --compact"
}

test_sqlite_copia_consistente() {
  run_script run; rc_ok
  has ".timeout 30000"
  has "VACUUM INTO '$T/dumps/uptime-kuma.sqlite3'"
  has "$T/dumps/uptime-kuma.sqlite3 PRAGMA quick_check"
}

test_sqlite_reprovado() {
  export QUICK_CHECK="*** in database main ***"
  run_script run; rc_err
  [[ ! -e "$T/dumps/vaultwarden.sqlite3" ]] || fail "manteve cópia reprovada"
  hasnt "status=up"
}

test_comando_travado_estoura_o_tempo() {
  echo 'DUMP_TIMEOUT=1' >>"$T/backup.env"
  export HANG_CONTAINER=postgres
  local inicio=$SECONDS
  run_script run; rc_err
  ((SECONDS - inicio < 10)) || fail "não interrompeu o comando travado"
  [[ "$OUT" == *"ERRO:"*"postgres"* ]] || fail "mensagem não cita postgres"
  count "status=down" 1
}

test_aviso_recusado_conta_como_falha() {
  # um redirecionamento passaria pelo curl -f sem o Kuma receber nada
  export CURL_BODY="<a href=/login>Found</a>"
  run_script run; rc_err
  [[ "$OUT" == *"ERRO:"*"Uptime Kuma"* ]] || fail "mensagem não cita o Uptime Kuma"
}

test_ping_ok() {
  run_script ping; rc_ok
  count "status=up" 1
}

test_ping_sem_url_falha() {
  echo 'KUMA_PUSH_URL=""' >>"$T/backup.env"
  run_script ping; rc_err
  [[ "$OUT" == *"URL push"* ]] || fail "mensagem não explica"
  hasnt "curl"
}

total=0; falhas=0
for t in $(declare -F | awk '$3 ~ /^test_/ {print $3}'); do
  total=$((total + 1))
  if (setup; trap 'rm -rf "$T"' EXIT; "$t"); then echo "ok     $t"; else echo "FALHOU $t"; falhas=$((falhas + 1)); fi
done
echo "$((total - falhas))/$total testes passaram"
[[ $falhas -eq 0 ]]

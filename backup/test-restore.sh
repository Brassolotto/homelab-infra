#!/usr/bin/env bash
# Testa o restore-test.sh com homelab-backup, docker e sqlite3 simulados.
SCRIPT="$(cd "$(dirname "$0")" && pwd)/restore-test.sh"

setup() {
  T="$(mktemp -d)"
  mkdir -p "$T/bin" "$T/tmp"
  CALLS="$T/calls.log"; : >"$CALLS"
  cat >"$T/bin/homelab-backup" <<'EOF'
#!/usr/bin/env bash
echo "homelab-backup $*" >>"$CALLS"
alvo="${!#}"
mkdir -p "$alvo/var/lib/homelab-backup/dumps" "$alvo/home/u/apps/n8n"
echo "services: {}" >"$alvo/home/u/apps/n8n/docker-compose.yml"
for f in postgres.sql paperless-db.sql vaultwarden.sqlite3 uptime-kuma.sqlite3; do
  [[ "$f" == "${FALTA:-}" ]] || echo dados >"$alvo/var/lib/homelab-backup/dumps/$f"
done
EOF
  cat >"$T/bin/docker" <<'EOF'
#!/usr/bin/env bash
echo "docker $*" >>"$CALLS"
case "$*" in
  *pg_isready*) exit 0 ;;
  *datname*) printf '%s\n' ${BANCOS:-postgres n8n evolution typebot twenty paperless} ;;
  *"exec -i"*)
    cat >/dev/null
    echo 'ERROR:  role "postgres" already exists' >&2
    [[ -z "${ERRO_SQL:-}" ]] || echo "ERROR:  $ERRO_SQL" >&2
    ;;
esac
EOF
  cat >"$T/bin/sqlite3" <<'EOF'
#!/usr/bin/env bash
echo "${INTEGRIDADE:-ok}"
EOF
  chmod +x "$T/bin/"*
}

run_script() {
  OUT="$(CALLS="$CALLS" PATH="$T/bin:$PATH" RESTORE_BASE="$T/tmp" bash "$SCRIPT" 2>&1)"
  RC=$?
}

fail() { echo "  falhou: $*"; echo "  saída: $OUT"; exit 1; }
limpo() {
  [[ -z "$(ls -A "$T/tmp")" ]] || fail "sobraram arquivos restaurados"
  grep -q "docker rm -f" "$CALLS" || fail "não removeu o container descartável"
}
reprova() { # trecho esperado na mensagem
  [[ $RC -ne 0 ]] || fail "aprovou"
  [[ "$OUT" == *"$1"* ]] || fail "mensagem não cita: $1"
  [[ "$OUT" != *"RESTAURAÇÃO OK"* ]] || fail "disse OK"
}

test_aprova_restauracao_boa() {
  run_script
  [[ $RC -eq 0 ]] || fail "saída $RC"
  [[ "$OUT" == *"RESTAURAÇÃO OK"* ]] || fail "não disse OK"
  grep -q "homelab-backup restic r2 restore latest --target" "$CALLS" || fail "não restaurou do R2"
  grep -q -- "--network none" "$CALLS" || fail "container com rede"
  limpo
}

test_reprova_exportacao_ausente() {
  export FALTA=paperless-db.sql
  run_script; reprova paperless-db.sql
  [[ -z "$(ls -A "$T/tmp")" ]] || fail "sobraram arquivos restaurados"
}

test_reprova_erro_ao_carregar() {
  export ERRO_SQL='syntax error at or near "x"'
  run_script; reprova "syntax error"; limpo
}

test_reprova_banco_faltando() {
  export BANCOS="postgres n8n evolution typebot paperless"
  run_script; reprova twenty; limpo
}

test_reprova_sqlite_corrompido() {
  export INTEGRIDADE="database disk image is malformed"
  run_script; reprova vaultwarden; limpo
}

total=0; falhas=0
for t in $(declare -F | awk '$3 ~ /^test_/ {print $3}'); do
  total=$((total + 1))
  if (setup; trap 'rm -rf "$T"' EXIT; "$t"); then echo "ok     $t"; else echo "FALHOU $t"; falhas=$((falhas + 1)); fi
done
echo "$((total - falhas))/$total testes passaram"
[[ $falhas -eq 0 ]]

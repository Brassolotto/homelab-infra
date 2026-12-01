#!/usr/bin/env bash
# Testa a ativação do install.sh sem root: carrega as funções e simula os comandos.
INSTALL="$(cd "$(dirname "$0")" && pwd)/install.sh"

setup() {
  T="$(mktemp -d)"
  CALLS="$T/calls.log"; : >"$CALLS"
  mkdir -p "$T/bin" "$T/casa"
  : >"$T/backup.env"
  printf '#!/bin/bash\nexport RESTIC_PASSWORD=segredo\nrestic backup\n' >"$T/casa/backup.sh"
  printf '0 3 * * * %s/casa/backup.sh\n5 5 * * * outra-tarefa\n' "$T" >"$T/crontab"

  cat >"$T/bin/homelab-backup" <<'STUB'
#!/usr/bin/env bash
echo "homelab-backup $*" >>"$CALLS"
if [[ "$1" == ping ]]; then exit "${PING_RC:-0}"; fi
echo '[{"short_id":"abc"}]'
STUB
  cat >"$T/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
echo "systemctl $*" >>"$CALLS"
STUB
  cat >"$T/bin/crontab" <<'STUB'
#!/usr/bin/env bash
if [[ "$3" == -l ]]; then cat "$CRON_FILE"; else cat >"$CRON_FILE.novo" && mv "$CRON_FILE.novo" "$CRON_FILE"; fi
STUB
  chmod +x "$T/bin/"*
}

ativar_com() { # resposta
  OUT="$(echo "$1" | CALLS="$CALLS" CRON_FILE="$T/crontab" PATH="$T/bin:$PATH" bash -c '
    source "$1"; BIN="$2/bin/homelab-backup"; CONF="$2/backup.env"; CASA="$2/casa"; SUDO_USER="$(id -un)"
    ativar' _ "$INSTALL" "$T" 2>&1)"
  RC=$?
}

fail() { echo "  falhou: $*"; echo "  saída: $OUT"; exit 1; }
intacto() {
  ! grep -q "systemctl enable" "$CALLS" || fail "ligou o agendamento"
  [[ -f "$T/casa/backup.sh" ]] || fail "apagou o backup.sh"
  grep -q "casa/backup.sh" "$T/crontab" || fail "mexeu no crontab"
}

test_recusa_sem_alerta() {
  export PING_RC=1
  ativar_com s
  [[ $RC -ne 0 ]] || fail "ativou sem alerta funcionando"
  [[ "$OUT" == *"sem alerta funcionando"* ]] || fail "recusou pelo motivo errado"
  intacto
}

test_recusa_sem_senha_guardada() {
  ativar_com ""
  [[ $RC -ne 0 ]] || fail "ativou sem confirmação"
  [[ "$OUT" == *"nada foi alterado"* ]] || fail "recusou pelo motivo errado"
  intacto
}

test_ativa_com_confirmacao() {
  ativar_com s
  [[ $RC -eq 0 ]] || fail "saída $RC"
  grep -q "systemctl enable --now homelab-backup.timer" "$CALLS" || fail "não ligou o agendamento"
  ! grep -q "casa/backup.sh" "$T/crontab" || fail "linha antiga continua no crontab"
  grep -q "outra-tarefa" "$T/crontab" || fail "perdeu outra tarefa do crontab"
  [[ ! -e "$T/casa/backup.sh" ]] || fail "backup.sh continua lá"
  ! grep -q segredo "$T/casa/backup.sh.old" || fail "senha ficou no .old"
}

total=0; falhas=0
for t in $(declare -F | awk '$3 ~ /^test_/ {print $3}'); do
  total=$((total + 1))
  if (setup; trap 'rm -rf "$T"' EXIT; "$t"); then echo "ok     $t"; else echo "FALHOU $t"; falhas=$((falhas + 1)); fi
done
echo "$((total - falhas))/$total testes passaram"
[[ $falhas -eq 0 ]]

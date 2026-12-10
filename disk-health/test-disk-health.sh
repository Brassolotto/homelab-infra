#!/usr/bin/env bash
# Testes do disk-health.sh com smartctl e curl simulados.
# Não precisa de root: tudo acontece dentro de um diretório temporário.
SCRIPT="$(cd "$(dirname "$0")" && pwd)/disk-health.sh"

setup() {
  T="$(mktemp -d)"
  CALLS="$T/calls.log"; : >"$CALLS"
  mkdir -p "$T/bin"

  # saída simulada; as variáveis mudam o cenário
  cat >"$T/bin/smartctl" <<'EOF'
#!/usr/bin/env bash
echo "smartctl $*" >>"$CALLS"
case "$1" in
  -H)
    cat <<SAIDA
smartctl 7.4 2023-08-01 r5530 [x86_64-linux] (local build)
=== START OF READ SMART DATA SECTION ===
SMART overall-health self-assessment test result: ${SAUDE:-PASSED}

ID# ATTRIBUTE_NAME          FLAG     VALUE WORST THRESH TYPE      UPDATED  WHEN_FAILED RAW_VALUE
  5 Reallocated_Sector_Ct   0x0033   200   200   140    Pre-fail  Always       -       ${REALOC:-0}
  9 Power_On_Hours          0x0032   080   080   000    Old_age   Always       -       15000
194 Temperature_Celsius     0x0022   112   100   000    Old_age   Always       -       ${TEMP:-38} (Min/Max 20/45)
197 Current_Pending_Sector  0x0032   200   200   000    Old_age   Always       -       ${PEND:-0}
198 Offline_Uncorrectable   0x0030   100   253   000    Old_age   Offline      -       0
SAIDA
    exit "${RC_H:-0}" ;;
  -l)
    if [[ -n "${TESTE:-}" ]]; then
      echo "Num  Test_Description    Status                  Remaining  LifeTime(hours)  LBA_of_first_error"
      echo "# 1  Short offline       ${TESTE}       00%     15000         -"
    else
      echo "No self-tests have been logged."
    fi ;;
  -t) exit "${RC_T:-0}" ;;
esac
EOF
  cat >"$T/bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >>"$CALLS"
resposta='{"ok":true}'
echo "${CURL_BODY:-$resposta}"
EOF
  chmod +x "$T/bin/"*

  cat >"$T/disk.env" <<EOF
DISK=/dev/sdz
KUMA_PUSH_URL="https://kuma.exemplo/api/push/abc?status=up&msg=OK&ping="
KUMA_CURL_OPTS=""
EOF
}

run_script() { # subcomando...
  OUT="$(CALLS="$CALLS" PATH="$T/bin:$PATH" DH_CONF="$T/disk.env" bash "$SCRIPT" "$@" 2>&1)"
  RC=$?
}

fail() { echo "  falhou: $*"; echo "  saída: $OUT"; sed 's/^/  chamada: /' "$CALLS"; exit 1; }
has() { grep -qF -- "$1" "$CALLS" || fail "esperava a chamada: $1"; }
hasnt() { ! grep -qF -- "$1" "$CALLS" || fail "não esperava a chamada: $1"; }
rc_ok() { [[ $RC -eq 0 ]] || fail "saída $RC, esperava 0"; }
rc_err() { [[ $RC -ne 0 ]] || fail "saída 0, esperava erro"; }

test_disco_saudavel_avisa_up() {
  run_script check; rc_ok
  has "smartctl -H -A /dev/sdz"
  has "status=up&msg=ok%20temp%3D38C%20realoc%3D0"
  hasnt "status=down"
}

test_url_sem_parametros_antigos() {
  run_script check; rc_ok
  hasnt "status=up&msg=OK&ping="
}

test_saude_reprovada_avisa_down() {
  SAUDE=FAILED run_script check; rc_err
  has "status=down"
}

test_setores_realocados_avisam_down() {
  REALOC=8 run_script check; rc_err
  has "status=down"
  [[ "$OUT" == *"setores realocados: 8"* ]] || fail "mensagem sem o número de setores"
}

test_limite_aceita_realocados_antigos() {
  echo "MAX_REALOCADOS=8" >>"$T/disk.env"
  REALOC=8 run_script check; rc_ok
  has "status=up"
}

test_setores_pendentes_avisam_down() {
  PEND=1 run_script check; rc_err
  has "status=down"
}

test_temperatura_alta_avisa_down() {
  TEMP=60 run_script check; rc_err
  has "status=down"
}

test_temperatura_com_min_max_lida_certo() {
  TEMP=41 run_script check; rc_ok
  has "temp%3D41C"
}

test_bit_de_falha_do_smartctl_avisa_down() {
  RC_H=8 run_script check; rc_err
  has "status=down"
}

test_smartctl_nao_abre_o_disco() {
  RC_H=2 run_script check; rc_err
  has "status=down&msg=smartctl%20falhou"
}

test_autoteste_com_erro_avisa_down() {
  TESTE="Completed: read failure" run_script check; rc_err
  has "status=down"
}

test_autoteste_ok_nao_atrapalha() {
  TESTE="Completed without error" run_script check; rc_ok
  has "status=up"
}

test_autoteste_em_andamento_nao_atrapalha() {
  TESTE="Self-test routine in progress" run_script check; rc_ok
  has "status=up"
}

test_kuma_sem_ok_conta_como_falha() {
  # um redirecionamento passaria pelo curl -f sem o Kuma receber nada
  CURL_BODY="<html>login</html>" run_script check; rc_err
}

test_sem_url_falha() {
  echo 'KUMA_PUSH_URL=""' >>"$T/disk.env"
  run_script check; rc_err
  hasnt "curl"
}

test_selftest_dispara_teste_curto() {
  run_script selftest; rc_ok
  has "smartctl -t short /dev/sdz"
  hasnt "curl"
}

test_selftest_que_nao_inicia_falha() {
  RC_T=4 run_script selftest; rc_err
}

test_sem_configuracao_falha() {
  rm "$T/disk.env"
  run_script check
  [[ $RC -eq 2 ]] || fail "saída $RC, esperava 2"
}

total=0; falhas=0
for t in $(declare -F | awk '$3 ~ /^test_/ {print $3}'); do
  total=$((total + 1))
  if (setup; trap 'rm -rf "$T"' EXIT; "$t"); then echo "ok     $t"; else echo "FALHOU $t"; falhas=$((falhas + 1)); fi
done
echo "$((total - falhas))/$total testes passaram"
[[ $falhas -eq 0 ]]

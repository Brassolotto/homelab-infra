#!/usr/bin/env bash
# Saúde do disco: lê o SMART e avisa o Uptime Kuma (push). O silêncio também vira alerta no Kuma.
# Uso: disk-health check | selftest
set -uo pipefail
umask 077

CONF="${DH_CONF:-/etc/homelab-disk/disk.env}"
[[ -r "$CONF" ]] || { echo "ERRO: configuração não encontrada ou sem permissão: $CONF (use sudo)" >&2; exit 2; }
# shellcheck source=/dev/null
source "$CONF"

: "${DISK:?defina DISK no $CONF}"
# limites: o disco já pode vir com algum setor realocado; o alerta é quando piora
: "${MAX_REALOCADOS:=0}"
: "${MAX_PENDENTES:=0}"
: "${MAX_INCORRIGIVEIS:=0}"
: "${MAX_TEMPERATURA:=55}"

log() { echo "$(date '+%F %T') $*"; }

avisar() { # up|down mensagem
  if [[ -z "${KUMA_PUSH_URL:-}" ]]; then
    echo "ERRO: URL push do Uptime Kuma não configurada" >&2
    return 1
  fi
  local resposta msg
  msg="$(printf '%s' "$2" | sed 's/ /%20/g; s/=/%3D/g; s/,/%2C/g')"
  # KUMA_CURL_OPTS vai sem aspas de propósito: são várias opções
  # shellcheck disable=SC2086
  resposta="$(curl -fsS -m 30 --retry 3 --retry-delay 10 --retry-all-errors \
    ${KUMA_CURL_OPTS:-} "${KUMA_PUSH_URL%%\?*}?status=$1&msg=$msg")" || return 1
  # um redirecionamento também sai com 0: só vale se o Kuma confirmar
  [[ "$resposta" == *'"ok":true'* ]]
}

atributo() { # nome -> valor bruto (primeiro número), vazio se o disco não tiver
  awk -v nome="$1" '$2 == nome { split($10, v, /[^0-9]/); print v[1]; exit }' <<<"$ATRIBUTOS"
}

checar() {
  local saida rc problemas=() saude realoc pend incorr temp teste
  saida="$(smartctl -H -A "$DISK" 2>&1)"; rc=$?
  # bits 0-1: comando ou dispositivo não abriram; 3: disco falhando; 4: atributo pré-falha abaixo do limite
  if (( rc & 3 )); then
    log "smartctl não conseguiu ler $DISK (código $rc)"
    avisar down "smartctl falhou (codigo $rc)" || log "aviso ao Kuma falhou"
    return 1
  fi
  (( rc & 8 )) && problemas+=("SMART diz que o disco está falhando")
  (( rc & 16 )) && problemas+=("atributo pré-falha abaixo do limite")

  saude="$(grep -E 'overall-health|SMART Health Status' <<<"$saida" | awk -F': *' '{print $2}' | tr -d ' ')"
  [[ "$saude" == PASSED || "$saude" == OK ]] || problemas+=("saúde geral: ${saude:-desconhecida}")

  ATRIBUTOS="$saida"
  realoc="$(atributo Reallocated_Sector_Ct)"
  pend="$(atributo Current_Pending_Sector)"
  incorr="$(atributo Offline_Uncorrectable)"
  temp="$(atributo Temperature_Celsius)"
  [[ -z "$temp" ]] && temp="$(atributo Airflow_Temperature_Cel)"

  (( ${realoc:-0} > MAX_REALOCADOS )) && problemas+=("setores realocados: $realoc")
  (( ${pend:-0} > MAX_PENDENTES )) && problemas+=("setores pendentes: $pend")
  (( ${incorr:-0} > MAX_INCORRIGIVEIS )) && problemas+=("setores incorrigíveis: $incorr")
  (( ${temp:-0} > MAX_TEMPERATURA )) && problemas+=("temperatura: ${temp}C")

  # o último auto-teste (linha "# 1"); sem nenhum registrado, não é problema
  teste="$(smartctl -l selftest "$DISK" 2>/dev/null | grep -m1 -E '^# ?1 ' || true)"
  if [[ -n "$teste" ]] && ! grep -qE 'Completed without error|in progress|Aborted by host|Interrupted' <<<"$teste"; then
    problemas+=("último auto-teste: $(awk '{$1=$2=""; print}' <<<"$teste" | sed -E 's/ +[0-9]+% .*//; s/^ +//')")
  fi

  local resumo="temp=${temp:-?}C realoc=${realoc:-?} pend=${pend:-?} incorr=${incorr:-?}"
  if (( ${#problemas[@]} )); then
    local texto
    texto="$(IFS=';'; echo "${problemas[*]}")"
    log "PROBLEMA: $texto ($resumo)"
    avisar down "$texto ($resumo)" || log "aviso ao Kuma falhou"
    return 1
  fi
  log "disco ok ($resumo)"
  avisar up "ok $resumo" || { echo "ERRO: aviso ao Kuma falhou" >&2; return 1; }
}

case "${1:-}" in
  check) checar ;;
  selftest)
    log "iniciando auto-teste curto em $DISK"
    smartctl -t short "$DISK" >/dev/null || { echo "ERRO: auto-teste não iniciou" >&2; exit 1; }
    ;;
  *) echo "uso: $0 check | selftest" >&2; exit 2 ;;
esac

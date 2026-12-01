#!/usr/bin/env bash
# Instala e ativa o backup do homelab.
#   sudo bash install.sh install    instala e configura (pode repetir)
#   sudo bash install.sh activate   liga o agendamento e aposenta o cron antigo
set -euo pipefail
umask 077

AQUI="$(cd "$(dirname "$0")" && pwd)"
CONF_DIR=/etc/homelab-backup
CONF="$CONF_DIR/backup.env"
SENHA="$CONF_DIR/restic.pass"
DUMP_DIR=/var/lib/homelab-backup/dumps
BIN=/usr/local/sbin/homelab-backup

morrer() { echo "ERRO: $*" >&2; exit 1; }

perguntar() { # variável texto [oculto]
  local valor=""
  while [[ -z "$valor" ]]; do
    if [[ "${3:-}" == oculto ]]; then
      read -rsp "$2: " valor
      echo
    else
      read -rp "$2: " valor
    fi
  done
  printf -v "$1" '%s' "$valor"
}

gravar() { # CHAVE valor  (substitui a linha no arquivo de configuração)
  local arquivo="$3"
  sed -i "/^$1=/d" "$arquivo"
  printf '%s=%q\n' "$1" "$2" >>"$arquivo"
}

configurar() {
  local conta bucket chave_id chave senha novo
  echo
  echo "Nada do que você digitar nos campos ocultos aparece na tela."
  perguntar senha "Senha atual do restic (a do backup.sh)" oculto
  perguntar conta "Cloudflare Account ID"
  perguntar bucket "Nome do bucket R2"
  perguntar chave_id "R2 Access Key ID" oculto
  perguntar chave "R2 Secret Access Key" oculto
  # aceita também o endpoint colado inteiro
  conta="${conta#https://}"
  conta="${conta%%.*}"

  novo="$(mktemp "$CONF_DIR/novo.XXXXXX")"
  printf '%s\n' "$senha" >"$SENHA"
  gravar APPS_DIR "$CASA/apps" "$novo"
  gravar EXTRA_PATHS "$CASA/homelab /etc" "$novo"
  gravar DUMP_DIR "$DUMP_DIR" "$novo"
  gravar LOCK_FILE /run/homelab-backup.lock "$novo"
  gravar LOCAL_REPO "$CASA/backups/homelab" "$novo"
  gravar R2_REPO "s3:https://$conta.r2.cloudflarestorage.com/$bucket" "$novo"
  gravar RESTIC_PASSWORD_FILE "$SENHA" "$novo"
  gravar AWS_ACCESS_KEY_ID "$chave_id" "$novo"
  gravar AWS_SECRET_ACCESS_KEY "$chave" "$novo"
  gravar AWS_DEFAULT_REGION auto "$novo"
  gravar PG_DUMPS "postgres:admin paperless-db:" "$novo"
  gravar SQLITE_DBS "vaultwarden:vaultwarden/data/db.sqlite3 uptime-kuma:uptime-kuma/data/kuma.db" "$novo"
  gravar KUMA_PUSH_URL "" "$novo"
  gravar KUMA_CURL_OPTS "" "$novo"

  echo "Conferindo a senha no repositório local..."
  if ! HB_CONF="$novo" "$BIN" restic local cat config >/dev/null; then
    rm -f "$novo" "$SENHA"
    morrer "o repositório local não abriu com essa senha. Rode o install de novo."
  fi
  echo "Conferindo o R2..."
  if ! HB_CONF="$novo" "$BIN" restic r2 cat config >/dev/null 2>&1; then
    if ! HB_CONF="$novo" "$BIN" restic r2 init; then
      rm -f "$novo" "$SENHA"
      morrer "não consegui acessar o R2. Confira Account ID, bucket e chaves, e rode o install de novo."
    fi
  fi
  mv "$novo" "$CONF"
}

configurar_kuma() {
  local url host caminho detectado
  echo
  echo "URL push do Uptime Kuma (monitor do tipo Push). Enter para pular ou manter a atual."
  read -rp "URL push: " url
  [[ -n "$url" ]] || return 0
  caminho="/api/push/${url##*/api/push/}"
  caminho="${caminho%%\?*}"
  [[ "$url" == */api/push/?* ]] || morrer "essa não parece uma URL push (falta /api/push/...)"

  # o script fala com o Kuma pelo Traefik do próprio servidor, sem sair para a internet
  detectado="$(docker inspect uptime-kuma --format '{{range .Config.Labels}}{{println .}}{{end}}' |
    grep -oP 'Host\(`\K[^`]+' | head -1 || true)"
  read -rp "Host interno do Uptime Kuma [${detectado}]: " host
  host="${host:-$detectado}"
  [[ -n "$host" ]] || morrer "host não informado"

  gravar KUMA_PUSH_URL "https://$host$caminho" "$CONF"
  # -k: o certificado interno é de uma CA local (mkcert) que o root não conhece
  gravar KUMA_CURL_OPTS "-k --resolve $host:443:127.0.0.1" "$CONF"
  echo "URL push gravada."
}

instalar() {
  command -v sqlite3 >/dev/null || { apt-get update && apt-get install -y sqlite3; }
  install -d -m 700 "$CONF_DIR" /var/lib/homelab-backup "$DUMP_DIR"
  install -o root -g root -m 755 "$AQUI/homelab-backup.sh" "$BIN"
  install -o root -g root -m 644 "$AQUI"/systemd/homelab-backup*.service "$AQUI"/systemd/homelab-backup*.timer /etc/systemd/system/
  systemctl daemon-reload

  if [[ -f "$CONF" ]]; then
    echo "Configuração existente mantida: $CONF"
  else
    configurar
  fi
  configurar_kuma
  echo
  echo "instalação concluída. O agendamento ainda está desligado."
  echo "Próximo passo: sudo homelab-backup run"
}

ativar() {
  [[ -f "$CONF" ]] || morrer "rode primeiro: sudo bash install.sh install"
  "$BIN" restic r2 snapshots --json | grep -q '"short_id"' ||
    morrer "ainda não há snapshot no R2. Rode antes: sudo homelab-backup run"
  "$BIN" ping || morrer "sem alerta funcionando não ativo. Rode o install de novo e informe a URL push."

  local resposta=""
  echo
  echo "O backup.sh antigo vai ser apagado. Sem a senha do restic, nenhum backup abre."
  read -rp "Você guardou a senha do restic FORA do servidor? [s/N] " resposta || true
  [[ "$resposta" == [sS] ]] || morrer "nada foi alterado. Guarde a senha e rode o activate de novo."

  systemctl enable --now homelab-backup.timer homelab-backup-check.timer

  if crontab -u "$SUDO_USER" -l 2>/dev/null | grep -qF "$CASA/backup.sh"; then
    { crontab -u "$SUDO_USER" -l | grep -vF "$CASA/backup.sh" || true; } | crontab -u "$SUDO_USER" -
    echo "linha antiga removida do crontab"
  fi
  if [[ -f "$CASA/backup.sh" ]]; then
    sed '/RESTIC_PASSWORD=/d' "$CASA/backup.sh" >"$CASA/backup.sh.old"
    chown "$SUDO_USER": "$CASA/backup.sh.old"
    chmod 600 "$CASA/backup.sh.old"
    rm "$CASA/backup.sh"
    echo "backup.sh aposentado (backup.sh.old, sem a senha)"
  fi
  systemctl list-timers 'homelab-backup*' --no-pager
}

principal() {
  [[ $EUID -eq 0 ]] || morrer "rode com sudo"
  [[ -n "${SUDO_USER:-}" && "$SUDO_USER" != root ]] || morrer "rode com sudo a partir do seu usuário, não como root direto"
  CASA="$(getent passwd "$SUDO_USER" | cut -d: -f6)"
  case "${1:-}" in
    install) instalar ;;
    activate) ativar ;;
    *) echo "uso: sudo bash install.sh install | activate" >&2; exit 2 ;;
  esac
}

# permite que o test-install.sh carregue as funções sem executar nada
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then principal "$@"; fi

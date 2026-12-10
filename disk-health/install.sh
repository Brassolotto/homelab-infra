#!/usr/bin/env bash
# Instala o disk-health.
# Uso: sudo bash install.sh install   (copia arquivos e pede a URL push)
#      sudo bash install.sh activate  (testa a leitura e liga os timers)
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
CONF_DIR=/etc/homelab-disk
CONF="$CONF_DIR/disk.env"
BACKUP_CONF=/etc/homelab-backup/backup.env

morrer() { echo "ERRO: $*" >&2; exit 1; }

gravar() { # CHAVE valor  (substitui a linha no arquivo de configuração)
  local tmp
  tmp="$(mktemp "$CONF_DIR/.disk.env.XXXXXX")"
  grep -v "^$1=" "$CONF" >"$tmp" || true
  printf '%s="%s"\n' "$1" "$2" >>"$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$CONF"
}

configurar_kuma() {
  local url caminho host detectado
  echo
  echo "URL push do monitor \"Disco\" no Uptime Kuma. Enter para pular ou manter a atual."
  read -rp "URL push: " url
  [[ -n "$url" ]] || return 0
  [[ "$url" == */api/push/?* ]] || morrer "essa não parece uma URL push (falta /api/push/...)"
  caminho="/api/push/${url##*/api/push/}"
  caminho="${caminho%%\?*}"

  # mesmo caminho do backup: Kuma pelo Traefik do próprio servidor, sem sair para a internet
  detectado="$(grep -oP '^KUMA_PUSH_URL="?https://\K[^/"]+' "$BACKUP_CONF" 2>/dev/null || true)"
  read -rp "Host interno do Uptime Kuma [${detectado}]: " host
  host="${host:-$detectado}"
  [[ -n "$host" ]] || morrer "host não informado"

  gravar KUMA_PUSH_URL "https://$host$caminho"
  # -k: o certificado interno é de uma CA local que o root não conhece
  gravar KUMA_CURL_OPTS "-k --resolve $host:443:127.0.0.1"
  echo "URL push gravada."
}

instalar() {
  command -v smartctl >/dev/null || morrer "smartctl não encontrado: apt install smartmontools"
  install -o root -g root -m 755 "$DIR/disk-health.sh" /usr/local/sbin/disk-health
  install -o root -g root -m 644 "$DIR"/systemd/*.service "$DIR"/systemd/*.timer /etc/systemd/system/
  systemctl daemon-reload
  install -d -o root -g root -m 700 "$CONF_DIR"
  [[ -f "$CONF" ]] || install -o root -g root -m 600 "$DIR/disk.env.exemplo" "$CONF"
  configurar_kuma
  echo
  echo "Instalado. Confira com: sudo disk-health check"
  echo "Depois ative com: sudo bash $DIR/install.sh activate"
}

ativar() {
  /usr/local/sbin/disk-health check || morrer "a leitura ou o aviso falhou; corrija antes de ativar"
  systemctl enable --now disk-health.timer disk-health-selftest.timer
  systemctl list-timers 'disk-health*' --no-pager
}

[[ $EUID -eq 0 ]] || morrer "rode com sudo"
case "${1:-}" in
  install) instalar ;;
  activate) ativar ;;
  *) echo "uso: sudo bash $0 install | activate" >&2; exit 2 ;;
esac

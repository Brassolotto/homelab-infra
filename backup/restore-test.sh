#!/usr/bin/env bash
# Prova que o backup do R2 abre: restaura numa pasta temporária, carrega os dumps num
# Postgres descartável sem rede, confere os SQLite e apaga tudo no final.
#   sudo bash restore-test.sh
set -uo pipefail
umask 077

CONTAINER=hb-restore-test
ALVO="$(mktemp -d "${RESTORE_BASE:-/var/tmp}/restore-test.XXXXXX")" || exit 1

limpar() {
  docker rm -f "$CONTAINER" >/dev/null 2>&1
  rm -rf "$ALVO" # o restaurado tem senhas em texto puro
}
trap limpar EXIT
trap 'exit 130' INT TERM

reprovar() { echo "REPROVADO: $*" >&2; exit 1; }

echo "1/4 restaurando o snapshot mais recente do R2..."
homelab-backup restic r2 restore latest --target "$ALVO" || reprovar "o restic não conseguiu restaurar"

echo "2/4 conferindo os arquivos..."
DUMPS="$ALVO/var/lib/homelab-backup/dumps"
for f in postgres.sql paperless-db.sql vaultwarden.sqlite3 uptime-kuma.sqlite3; do
  [[ -s "$DUMPS/$f" ]] || reprovar "exportação ausente ou vazia: $f"
done
composes=$(find "$ALVO/home" -name docker-compose.yml | wc -l)
[[ $composes -gt 0 ]] || reprovar "nenhum docker-compose.yml restaurado"
echo "    4 exportações e $composes arquivos docker-compose.yml"

echo "3/4 carregando os dumps num Postgres descartável..."
carregar() { # arquivo bancos-esperados...
  local arquivo="$1" erros bancos b pronto=""
  shift
  docker rm -f "$CONTAINER" >/dev/null 2>&1
  docker run -d --rm --name "$CONTAINER" --network none -e POSTGRES_PASSWORD=descartavel postgres:16-alpine >/dev/null ||
    reprovar "não consegui subir o Postgres descartável"
  # só TCP: o servidor temporário da inicialização responde apenas no socket
  for _ in $(seq 60); do
    docker exec "$CONTAINER" pg_isready -q -h 127.0.0.1 && { pronto=1; break; }
    sleep 1
  done
  [[ -n "$pronto" ]] || reprovar "o Postgres descartável não ficou pronto"

  docker exec -i "$CONTAINER" psql -U postgres -d postgres -q <"$DUMPS/$arquivo" >/dev/null 2>"$ALVO/erros.log"
  # "role postgres already exists" é esperado: o usuário já nasce com o container
  erros="$(grep 'ERROR:' "$ALVO/erros.log" | grep -v 'role "postgres" already exists')"
  [[ -z "$erros" ]] || reprovar "erro ao carregar $arquivo: $(head -c 200 <<<"$erros")"

  bancos="$(docker exec "$CONTAINER" psql -U postgres -tAc "select datname from pg_database where not datistemplate")"
  for b in "$@"; do
    grep -qx "$b" <<<"$bancos" || reprovar "banco ausente depois de carregar $arquivo: $b"
  done
  echo "    $arquivo ok: $(grep -vx postgres <<<"$bancos" | tr '\n' ' ')"
  [[ $(grep -vcx postgres <<<"$bancos") -gt 0 ]] || reprovar "$arquivo não trouxe nenhum banco"
}
carregar postgres.sql n8n evolution typebot twenty
carregar paperless-db.sql

echo "4/4 conferindo os SQLite..."
for f in vaultwarden.sqlite3 uptime-kuma.sqlite3; do
  [[ "$(sqlite3 "$DUMPS/$f" 'PRAGMA integrity_check')" == ok ]] || reprovar "$f falhou na verificação de integridade"
  echo "    $f ok"
done

echo "RESTAURAÇÃO OK"

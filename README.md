# 🏠 Homelab Infra

Infraestrutura self-hosted rodando em produção (uso pessoal) num Ubuntu Server 24.04 LTS. É também o laboratório onde testo automações e agentes de IA antes de levar a solução para clientes de consultoria.

Este repositório documenta a arquitetura, as decisões técnicas e os principais "gotchas" resolvidos no caminho. Os arquivos de configuração aqui são **exemplos sanitizados**, sem IPs reais, domínios reais ou segredos.

---

## 🎯 Objetivo do projeto

Manter, sozinho, uma stack que normalmente é operada por um time:

- Acesso remoto seguro sem abrir portas no roteador (VPN mesh)
- Exposição pública seletiva, com login na borda (tunnel + controle de acesso, não port-forward)
- Reverse proxy com HTTPS e roteamento por domínio
- Backups automatizados, verificados e com restauração testada
- Monitoramento com alerta no celular (serviços, backup e saúde do disco)
- DNS próprio para a rede de casa
- Um ambiente de laboratório para soluções de clientes: automação, integrações e IA

---

## 🏗️ Arquitetura

```mermaid
flowchart TB
    subgraph Internet["🌐 Internet"]
        User[Usuário externo]
    end

    subgraph CF["Cloudflare"]
        Access[Access - login na borda]
        Tunnel[Cloudflare Tunnel]
    end

    subgraph Tailnet["🔒 Tailscale (privado)"]
        Device[Dispositivos confiáveis]
    end

    subgraph Server["Ubuntu Server 24.04 LTS"]
        Traefik[Traefik - reverse proxy / HTTPS]
        AdGuard[AdGuard Home - DNS]
        N8N[n8n]
        Files[FileBrowser Quantum]
        Kuma[Uptime Kuma]
        Homepage[Homepage]
        Portainer[Portainer]
        DB[(Postgres)]
        Restic[Restic - backup]
        Disk[disk-health - SMART]
    end

    User --> Access --> Tunnel --> Traefik
    Device -->|subnet router + DNS| AdGuard
    Device --> Traefik
    Traefik --> N8N
    Traefik --> Files
    Traefik --> Kuma
    Traefik --> Homepage
    Traefik --> Portainer
    N8N --> DB
    Restic -.->|diário, 3h| R2[Cloudflare R2]
    Restic -.->|ok / falha| Kuma
    Disk -.->|ok / falha| Kuma
    Kuma -.->|alerta| Telegram[Telegram]
```

**Dois caminhos de acesso, por desenho:**

- **Privado (Tailscale):** dispositivos confiáveis entram na VPN mesh e alcançam os serviços internos. O servidor também é *subnet router*, então a rede de casa inteira fica acessível de fora sem abrir porta. É o caminho padrão para administração.
- **Público (Cloudflare Tunnel + Access):** só o que precisa ser alcançável de fora passa pelo túnel outbound, e cada rota exige login por e-mail na borda da Cloudflare. Nenhuma porta fica aberta no roteador em nenhum dos dois casos.

---

## 🧱 Stack

**Sempre ligados**

| Componente | Função |
|---|---|
| Ubuntu Server 24.04 LTS | Sistema operacional base |
| Docker + Docker Compose | Runtime dos serviços, um compose por app |
| Traefik | Reverse proxy com HTTPS e roteamento por domínio |
| Tailscale | VPN mesh e subnet router |
| Cloudflare Tunnel + Access | Exposição pública seletiva, com login na borda |
| AdGuard Home | DNS da rede de casa, com bloqueio de anúncios |
| FileBrowser Quantum | Arquivos da casa, acessíveis de qualquer lugar |
| n8n | Automação de workflows e agentes de IA (laboratório de consultoria) |
| Postgres + Redis | Bancos compartilhados pelos apps |
| Uptime Kuma | Monitoramento e alertas por Telegram |
| Homepage + Portainer | Painel de entrada e gestão visual dos containers |
| Restic + Cloudflare R2 | Backups criptografados, local e fora de casa |
| disk-health | Leitura diária do SMART do disco, com alerta |

**Laboratório, ligados sob demanda:** Ollama (modelos locais), Twenty (CRM), Paperless-ngx (documentos com OCR) e outros. Ficam parados com os dados preservados e sobem quando um teste pede.

---

## 🔧 Decisões técnicas e troubleshooting

### Conflito de DNS: systemd-resolved vs Tailscale

O `systemd-resolved` do Ubuntu disputa com o MagicDNS do Tailscale pelo resolver padrão, causando resolução inconsistente de nomes internos. Resolvido assim:

- `Domains=~.` na interface do Tailscale, para o `systemd-resolved` tratar o Tailscale como autoritativo.
- `/etc/resolv.conf` travado com `chattr +i`, impedindo que outros processos sobrescrevam a configuração no boot.
- Tailscale com `--accept-dns=false`, deixando a resolução de fato a cargo do AdGuard Home.

### Permissões de container: nunca `chown -R` global

Rodar `chown -R` na pasta de apps inteira quebra serviços que esperam UID/GID específicos dentro do container. A permissão é mapeada **por serviço** (ex.: Grafana `472:472`, Prometheus `65534:65534`, demais `1000:1000`).

### Segredos: um por uso, fora do compose

Cada app tem seu `.env` com modo 600, e o compose só referencia `${VARIAVEL}`. Um segredo vazado afeta uma coisa só, e o compose pode ser lido sem expor nada.

### Atualizações: versão fixa, um serviço por vez

Nada de `latest`. Cada serviço é atualizado sozinho, dentro da mesma versão principal, com cópia do compose para voltar atrás e teste antes de apagar a cópia. Ferramentas que sugerem versões automaticamente erraram mais de uma vez, então a versão vem das notas de lançamento.

### n8n: a chave de criptografia não troca no mesmo banco

No n8n 2.x, a `N8N_ENCRYPTION_KEY` protege também chaves internas guardadas no banco. Subir o n8n com outra chave num banco existente falha com `Deployment key ... cannot be read with this instance encryption key`. O caminho é o da documentação: exportar credenciais e workflows, subir com banco e pasta de dados vazios, recriar o dono e importar.

### Backups

Restic todo dia às 3h, disparado por um timer do systemd, com cópias criptografadas e independentes em dois lugares: no disco do servidor e no Cloudflare R2.

- Antes da cópia, os bancos são exportados de forma consistente (`pg_dumpall` no Postgres, `VACUUM INTO` nos SQLite).
- Retenção de 7 diários, 4 semanais e 6 mensais, com `restic check` semanal.
- Um monitor *push* do Uptime Kuma recebe "ok" só quando todas as etapas dão certo e avisa por Telegram em caso de falha ou silêncio.
- `backup/restore-test.sh` restaura do R2 e carrega os dumps num Postgres descartável.

Código em [`backup/`](backup/): `sudo bash install.sh install`, depois `sudo homelab-backup run` e `sudo bash install.sh activate`.

**Lição cara:** a versão anterior rodava `sudo -E` pelo cron, o `sudo` recusava, e o script gravava "Backup concluído" sem olhar o código de saída. Foram meses sem backup e com o log dizendo o contrário. Hoje o sucesso é verificado, a falha avisa e a restauração é testada.

### Saúde do disco

O servidor tem um disco só, então um defeito nele é a falha mais provável de derrubar tudo. O [`disk-health/`](disk-health/) lê o SMART todo dia (saúde geral, setores realocados, pendentes e incorrigíveis, temperatura e o último auto-teste) e avisa o Uptime Kuma; um auto-teste curto roda toda semana. Se o script parar de rodar, o silêncio também vira alerta.

Instalação: `sudo bash install.sh install`, depois `sudo bash install.sh activate`.

---

## 📂 Estrutura deste repositório

```
homelab-infra/
├── README.md
├── docker-compose-exemplo.yml   # exemplo sanitizado da stack
├── backup/                      # script, instalador, timers e testes do backup
└── disk-health/                 # SMART diário, auto-teste semanal, timers e testes
```

Os testes rodam sem root, com os comandos externos simulados: `bash backup/test-*.sh` e `bash disk-health/test-disk-health.sh`.

---

## 🚧 Próximos passos

- [ ] Serviços de laboratório para consultoria em IA: RAG sobre documentos, modelos locais e agentes no n8n
- [ ] WhatsApp para clientes pela API oficial (Cloud API) no n8n, em vez de APIs não oficiais
- [ ] Nobreak para o servidor e o roteador
- [ ] Pipeline simples de CI com GitHub Actions para rodar os testes e validar configs

---

## ⚠️ Nota

Este é um laboratório pessoal de aprendizado contínuo. Os arquivos de configuração neste repositório são exemplos sanitizados, sem IPs, domínios ou credenciais reais. Produção de cliente roda fora daqui.

#!/usr/bin/env bash
# Instala ou atualiza o servidor L2Remote (ID + Relay) numa VPS Debian/Ubuntu
# que já pode ter outros serviços rodando. Não mexe nos serviços existentes.
# Uso: sudo ./instalar.sh remote.suaempresa.com.br
set -euo pipefail
DOMINIO="${1:?Informe o domínio, ex: sudo ./instalar.sh remote.suaempresa.com.br}"
PASTA=/opt/l2remote

[ "$(id -u)" -eq 0 ] || { echo "ERRO: rode com sudo."; exit 1; }

echo "== 1/5 Verificando portas 21115-21119 =="
OCUPADAS=$(ss -tulnpH 2>/dev/null | awk '{print $5" "$7}' | grep -E ':(2111[5-9])\b' || true)
if [ -n "$OCUPADAS" ] && ! docker ps --format '{{.Names}}' 2>/dev/null | grep -q '^l2r-'; then
  echo "ERRO: estas portas já estão em uso por outro serviço:"
  echo "$OCUPADAS"
  echo "Nada foi alterado. Me envie esta saída para ajustarmos as portas."
  exit 1
fi
echo "Portas livres."

echo "== 2/5 Docker =="
if command -v docker >/dev/null; then
  echo "Docker já instalado ($(docker --version)). Mantendo como está."
else
  # Instala pelo repositório apt oficial do Docker (pacotes assinados com GPG),
  # em vez de executar um script baixado (curl | sh) como root.
  . /etc/os-release
  case "$ID" in debian|ubuntu) ;; *) echo "ERRO: sistema $ID não suportado por este script."; exit 1 ;; esac
  echo "Docker não encontrado. Instalando pelo repositório oficial ($ID $VERSION_CODENAME)..."
  apt-get update
  apt-get install -y ca-certificates curl
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL "https://download.docker.com/linux/$ID/gpg" -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/$ID $VERSION_CODENAME stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update
  apt-get install -y docker-ce docker-ce-cli containerd.io docker-compose-plugin
fi
docker compose version >/dev/null 2>&1 || { echo "ERRO: falta o plugin 'docker compose'. Instale com: apt install docker-compose-plugin"; exit 1; }

echo "== 3/5 Subindo containers l2r-id e l2r-relay =="
mkdir -p "$PASTA/data"
cp docker-compose.yml "$PASTA/"
echo "L2R_DOMINIO=${DOMINIO}" > "$PASTA/.env"
chmod 600 "$PASTA/.env"
cd "$PASTA"
docker compose -p l2remote up -d

echo "== 4/5 Protegendo a chave do servidor =="
for i in $(seq 1 15); do [ -f data/id_ed25519 ] && break; sleep 1; done
[ -f data/id_ed25519 ] || { echo "ERRO: a chave não foi gerada. Veja: docker logs l2r-id"; exit 1; }
chmod 700 data
chmod 600 data/id_ed25519
echo "Permissões ajustadas. Faça backup criptografado de $PASTA/data/id_ed25519 fora da VPS:"
echo "se ela for perdida, todos os instaladores precisam ser refeitos."

echo "== 5/5 Firewall =="
# Portas usadas: TCP 21115-21117 e UDP 21116.
# 21118/21119 são WebSocket (cliente web), sem TLS: ficam fechadas.
if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
  ufw allow 21115:21117/tcp
  ufw allow 21116/udp
  ufw deny 21118:21119/tcp
  echo "Regras adicionadas no ufw (21118-21119 bloqueadas)."
else
  echo "ATENÇÃO: ufw não está ativo, então 21118 e 21119 (WebSocket, sem TLS) estão abertas."
  echo "No firewall do painel do provedor, libere SOMENTE: TCP 21115-21117 e UDP 21116,"
  echo "e mantenha bloqueadas TCP 21118-21119. (Não ativamos o ufw aqui para não"
  echo "derrubar o SSH nem os outros serviços desta VPS.)"
fi

echo
echo "==== Servidor L2Remote no ar ===="
echo "Domínio: ${DOMINIO}"
echo "Chave pública (envie para o Claude):"
cat "$PASTA/data/id_ed25519.pub"; echo

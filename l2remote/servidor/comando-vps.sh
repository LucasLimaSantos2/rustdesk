# Cole este bloco inteiro no terminal da VPS (como root).
# Roda num subshell com "set -euo pipefail": se algo falhar, para ali
# sem fechar a sua sessão SSH.
(
set -euo pipefail
D=remote.l2automate.com.br
if ss -tuln | grep -E ':2111[5-9]\b' && ! docker ps --format '{{.Names}}' 2>/dev/null | grep -q '^l2r-'; then
  echo ">>> PARE: portas ocupadas. Me mande o texto acima."; exit 1
fi
command -v docker >/dev/null || { echo ">>> Docker não instalado. Use o instalar.sh (instala pelo repositório oficial)."; exit 1; }
mkdir -p /opt/l2remote/data && cd /opt/l2remote
echo "L2R_DOMINIO=$D" > .env && chmod 600 .env
cat > docker-compose.yml <<'YML'
x-imagem: &imagem rustdesk/rustdesk-server:1.1.16@sha256:8ecdab65deb7c84652a626380e31d11a8f1fbafd97916d57f95c20628f943c00
services:
  hbbs:
    container_name: l2r-id
    image: *imagem
    command: hbbs -r ${L2R_DOMINIO}:21117 -k _
    volumes:
      - ./data:/root
    network_mode: host
    depends_on:
      - hbbr
    restart: unless-stopped
  hbbr:
    container_name: l2r-relay
    image: *imagem
    command: hbbr -k _
    volumes:
      - ./data:/root
    network_mode: host
    restart: unless-stopped
YML
docker compose -p l2remote up -d
for i in $(seq 1 15); do [ -f data/id_ed25519 ] && break; sleep 1; done
chmod 700 data && chmod 600 data/id_ed25519
if ufw status 2>/dev/null | grep -q "Status: active"; then
  ufw allow 21115:21117/tcp; ufw allow 21116/udp; ufw deny 21118:21119/tcp
else
  echo ">>> ATENÇÃO: ufw inativo. No painel do provedor libere só TCP 21115-21117 e UDP 21116; bloqueie TCP 21118-21119."
fi
docker ps --filter name=l2r-
echo; echo ">>> CHAVE PUBLICA (me mande):"; cat /opt/l2remote/data/id_ed25519.pub; echo
)

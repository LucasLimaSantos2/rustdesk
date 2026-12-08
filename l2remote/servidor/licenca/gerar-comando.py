#!/usr/bin/env python3
"""Gera ../comando-licenca.sh: um bloco único para colar no terminal da VPS que instala ou
atualiza o serviço de licenças com os arquivos desta pasta. Rode de novo se mudar app.py,
Dockerfile, requirements.txt ou docker-compose.yml."""
import os

HERE = os.path.dirname(os.path.abspath(__file__))
FILES = ["app.py", "Dockerfile", "requirements.txt", "docker-compose.yml"]

parts = ['''# Cole este bloco inteiro no terminal da VPS (como root). Instala ou atualiza o serviço
# de licenças do L2Remote em /opt/l2remote/licenca. Não mexe no hbbs/hbbr nem em outros serviços.
# Arquivo gerado por licenca/gerar-comando.py: não edite à mão.
(
set -euo pipefail
command -v docker >/dev/null || { echo ">>> Docker não instalado. Rode antes o instalar.sh."; exit 1; }
if ss -tlnH 2>/dev/null | grep -qE ':(21114|21120)\\b' && ! docker ps --format '{{.Names}}' | grep -q '^l2r-licenca$'; then
  echo ">>> PARE: porta 21114 ou 21120 já está em uso por outro serviço:"; ss -tlnpH | grep -E ':(21114|21120)\\b'; exit 1
fi
P=/opt/l2remote/licenca
mkdir -p "$P/data" && cd "$P"
''']
for name in FILES:
    with open(os.path.join(HERE, name), encoding="utf-8") as f:
        body = f.read()
    assert "L2R_EOF_MARK" not in body
    parts.append(f"cat > {name} <<'L2R_EOF_MARK'\n{body.rstrip()}\nL2R_EOF_MARK\n")
parts.append('''if ! grep -q '^L2R_ADMIN_SENHA=' .env 2>/dev/null; then
  echo "L2R_ADMIN_SENHA=$(head -c 24 /dev/urandom | base64 | tr -d '/+=' | head -c 24)" > .env
fi
chmod 600 .env
chown -R 10001:10001 data && chmod 700 data
docker compose -p l2remote-licenca up -d --build
for i in $(seq 1 20); do [ -f data/licenca_ed25519 ] && break; sleep 1; done
[ -f data/licenca_ed25519 ] || { echo ">>> ERRO: o serviço não subiu. Veja: docker logs l2r-licenca"; exit 1; }
if ufw status 2>/dev/null | grep -q "Status: active"; then
  ufw allow 21114/tcp
else
  echo ">>> ATENÇÃO: ufw inativo. No firewall do provedor libere TCP 21114 (NÃO libere a 21120)."
fi
docker ps --filter name=l2r-licenca
echo
echo ">>> CHAVE PUBLICA DE LICENCA (me mande):"
docker exec l2r-licenca python -I /app/app.py chave
echo
echo ">>> SENHA DO PAINEL (guarde num gerenciador de senhas; usuário: admin):"
sed -n 's/^L2R_ADMIN_SENHA=//p' .env
echo ">>> Faça backup de $P/data/licenca_ed25519 fora da VPS: sem ela, os programas param de aceitar licenças."
)
''')
with open(os.path.join(os.path.dirname(HERE), "comando-licenca.sh"), "w", encoding="utf-8", newline="\n") as f:
    f.write("".join(parts))
print("ok  comando-licenca.sh")

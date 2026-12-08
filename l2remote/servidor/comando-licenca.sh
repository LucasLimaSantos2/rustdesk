# Cole este bloco inteiro no terminal da VPS (como root). Instala ou atualiza o serviço
# de licenças do L2Remote em /opt/l2remote/licenca. Não mexe no hbbs/hbbr nem em outros serviços.
# Arquivo gerado por licenca/gerar-comando.py: não edite à mão.
(
set -euo pipefail
command -v docker >/dev/null || { echo ">>> Docker não instalado. Rode antes o instalar.sh."; exit 1; }
if ss -tlnH 2>/dev/null | grep -qE ':(21114|21120)\b' && ! docker ps --format '{{.Names}}' | grep -q '^l2r-licenca$'; then
  echo ">>> PARE: porta 21114 ou 21120 já está em uso por outro serviço:"; ss -tlnpH | grep -E ':(21114|21120)\b'; exit 1
fi
P=/opt/l2remote/licenca
mkdir -p "$P/data" && cd "$P"
cat > app.py <<'L2R_EOF_MARK'
#!/usr/bin/env python3
"""Serviço de licenças do L2Remote.

- API pública (porta 21114): os técnicos ativam a chave, revalidam e pedem o ticket de cada
  conexão. O pedido chega cifrado (sealed box) para a chave deste servidor; as respostas são
  assinadas com Ed25519, e o programa só aceita o que tiver essa assinatura.
- Painel do administrador (porta 21120, só em 127.0.0.1): criar chaves, validade, limite de PCs,
  bloquear e liberar troca de PC. Acesse por túnel SSH (veja o README).

Dados em /data: licencas.db (SQLite) e licenca_ed25519 (chave privada: faça backup!).
"""
import base64
import hmac
import html
import json
import os
import secrets
import sqlite3
import sys
import threading
import time
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs

from nacl.public import PrivateKey, SealedBox
from nacl.signing import SigningKey

DATA = os.environ.get("L2R_DATA", "/data")
API_PORT = int(os.environ.get("L2R_API_PORT", "21114"))
PANEL_PORT = int(os.environ.get("L2R_PANEL_PORT", "21120"))
PANEL_BIND = os.environ.get("L2R_PANEL_BIND", "0.0.0.0")  # o compose publica só em 127.0.0.1
ADMIN_USER = "admin"
ADMIN_PASS = os.environ.get("L2R_ADMIN_SENHA", "")

GRACE = 7 * 86400          # tolerância offline do token de ativação
TICKET_TTL = 10 * 60       # validade do ticket de cada conexão
MAX_SKEW = 10 * 60         # idade máxima de um pedido (contra repetição)
MAX_BODY = 8 * 1024
RATE = 30                  # pedidos por minuto por IP na API
ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"

DB_PATH = os.path.join(DATA, "licencas.db")
KEY_PATH = os.path.join(DATA, "licenca_ed25519")
db_lock = threading.Lock()


# ------------------------------------------------------------------ chaves e banco

def load_signing_key():
    if not os.path.exists(KEY_PATH):
        seed = secrets.token_bytes(32)
        fd = os.open(KEY_PATH, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "w") as f:
            f.write(base64.b64encode(seed).decode())
    with open(KEY_PATH) as f:
        return SigningKey(base64.b64decode(f.read().strip()))


SK = load_signing_key()
PUB_B64 = base64.b64encode(bytes(SK.verify_key)).decode()
UNSEAL = SealedBox(SK.to_curve25519_private_key())


def db():
    conn = sqlite3.connect(DB_PATH, timeout=10)
    conn.row_factory = sqlite3.Row
    return conn


def init_db():
    with db() as c:
        c.executescript("""
        CREATE TABLE IF NOT EXISTS licencas (
            id INTEGER PRIMARY KEY,
            chave TEXT UNIQUE NOT NULL,
            tecnico TEXT NOT NULL,
            max_pcs INTEGER NOT NULL DEFAULT 1,
            expira INTEGER NOT NULL DEFAULT 0,
            bloqueada INTEGER NOT NULL DEFAULT 0,
            obs TEXT NOT NULL DEFAULT '',
            criada INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS ativacoes (
            id INTEGER PRIMARY KEY,
            licenca_id INTEGER NOT NULL REFERENCES licencas(id),
            fp TEXT NOT NULL,
            pc TEXT NOT NULL DEFAULT '',
            l2r_id TEXT NOT NULL DEFAULT '',
            ip TEXT NOT NULL DEFAULT '',
            primeira INTEGER NOT NULL,
            ultima INTEGER NOT NULL,
            UNIQUE(licenca_id, fp)
        );
        CREATE TABLE IF NOT EXISTS eventos (
            id INTEGER PRIMARY KEY,
            ts INTEGER NOT NULL,
            licenca_id INTEGER,
            tipo TEXT NOT NULL,
            detalhe TEXT NOT NULL DEFAULT ''
        );
        """)


def log_event(c, lic_id, tipo, detalhe=""):
    c.execute("INSERT INTO eventos(ts, licenca_id, tipo, detalhe) VALUES (?,?,?,?)",
              (int(time.time()), lic_id, tipo, detalhe[:300]))


def new_key():
    return "L2R-" + "-".join("".join(secrets.choice(ALPHABET) for _ in range(4)) for _ in range(3))


def fmt_date(ts):
    if not ts:
        return "sem vencimento"
    return datetime.fromtimestamp(ts, timezone.utc).astimezone().strftime("%d/%m/%Y")


def fmt_dt(ts):
    return datetime.fromtimestamp(ts, timezone.utc).astimezone().strftime("%d/%m/%Y %H:%M")


def sign_json(obj):
    raw = json.dumps(obj, separators=(",", ":")).encode()
    return base64.b64encode(SK.sign(raw)).decode()


# ------------------------------------------------------------------ API dos técnicos

class Refuse(Exception):
    def __init__(self, code, message):
        super().__init__(message)
        self.code, self.message = code, message


def check_license(c, key):
    row = c.execute("SELECT * FROM licencas WHERE chave = ?", (key,)).fetchone()
    if row is None:
        raise Refuse("invalid_key", "Chave de licença não encontrada. Confira se digitou certo.")
    if row["bloqueada"]:
        raise Refuse("blocked", "Esta licença está bloqueada. Fale com a L2Automate.")
    if row["expira"] and row["expira"] < time.time():
        raise Refuse("expired", f"Esta licença venceu em {fmt_date(row['expira'])}. Fale com a L2Automate.")
    return row


def activation_token(lic, fp):
    now = int(time.time())
    until = now + GRACE
    if lic["expira"]:
        until = min(until, lic["expira"])
    return sign_json({"typ": "act", "lic": lic["id"], "fp": fp, "tech": lic["tecnico"],
                      "exp": lic["expira"], "iat": now, "until": until})


def handle_api(req, ip):
    op = req.get("op")
    key = str(req.get("key", "")).strip().upper()
    fp = str(req.get("fp", ""))
    ts = int(req.get("ts", 0) or 0)
    now = int(time.time())
    if abs(now - ts) > MAX_SKEW:
        raise Refuse("clock", "O relógio deste PC está errado. Acerte a data e a hora e tente de novo.")
    if len(fp) != 64 or not key:
        raise Refuse("bad_request", "Pedido inválido.")
    with db_lock, db() as c:
        lic = check_license(c, key)
        act = c.execute("SELECT * FROM ativacoes WHERE licenca_id = ? AND fp = ?",
                        (lic["id"], fp)).fetchone()
        pc = str(req.get("name", ""))[:80]
        l2r_id = str(req.get("id", ""))[:40]
        if op == "activate":
            if act is None:
                n = c.execute("SELECT COUNT(*) FROM ativacoes WHERE licenca_id = ?",
                              (lic["id"],)).fetchone()[0]
                if n >= lic["max_pcs"]:
                    log_event(c, lic["id"], "limite", f"{pc} ({l2r_id}) {ip}")
                    raise Refuse("limit", f"Esta chave já está ativa em {n} PC(s), o máximo permitido. "
                                          "Peça à L2Automate para liberar a troca de PC.")
                c.execute("INSERT INTO ativacoes(licenca_id, fp, pc, l2r_id, ip, primeira, ultima) "
                          "VALUES (?,?,?,?,?,?,?)", (lic["id"], fp, pc, l2r_id, ip, now, now))
                log_event(c, lic["id"], "ativacao", f"{pc} ({l2r_id}) {ip}")
            else:
                c.execute("UPDATE ativacoes SET pc=?, l2r_id=?, ip=?, ultima=? WHERE id=?",
                          (pc, l2r_id, ip, now, act["id"]))
            return {"ok": True, "token": activation_token(lic, fp)}
        if act is None:
            raise Refuse("not_activated", "Este PC não está mais ativado nesta licença. Ative a chave de novo.")
        if op == "validate":
            c.execute("UPDATE ativacoes SET pc=?, l2r_id=?, ip=?, ultima=? WHERE id=?",
                      (pc or act["pc"], l2r_id or act["l2r_id"], ip, now, act["id"]))
            return {"ok": True, "token": activation_token(lic, fp)}
        if op == "ticket":
            src = str(req.get("from", ""))[:40]
            dst = str(req.get("to", ""))[:40]
            if not src or not dst:
                raise Refuse("bad_request", "Pedido inválido.")
            c.execute("UPDATE ativacoes SET ultima=?, ip=? WHERE id=?", (now, ip, act["id"]))
            log_event(c, lic["id"], "conexao", f"{src} -> {dst} ({act['pc']}) {ip}")
            ticket = sign_json({"typ": "tkt", "lic": lic["id"], "tech": lic["tecnico"],
                                "from": src, "to": dst, "iat": now, "exp": now + TICKET_TTL})
            return {"ok": True, "ticket": ticket}
    raise Refuse("bad_request", "Pedido inválido.")


_hits = {}
_hits_lock = threading.Lock()


def rate_limited(ip):
    now = time.time()
    with _hits_lock:
        recent = [t for t in _hits.get(ip, []) if now - t < 60]
        recent.append(now)
        _hits[ip] = recent
        if len(_hits) > 10000:
            _hits.clear()
        return len(recent) > RATE


class ApiHandler(BaseHTTPRequestHandler):
    server_version = "L2R"
    sys_version = ""
    timeout = 15

    def log_message(self, fmt, *args):
        pass

    def reply(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/api/v1/pubkey":
            return self.reply(200, {"pubkey": PUB_B64})
        self.reply(404, {"ok": False, "error": "not_found", "message": "Não encontrado."})

    def do_POST(self):
        ip = self.client_address[0]
        if self.path != "/api/v1/l2r":
            return self.reply(404, {"ok": False, "error": "not_found", "message": "Não encontrado."})
        if rate_limited(ip):
            return self.reply(429, {"ok": False, "error": "rate",
                                    "message": "Muitas tentativas. Aguarde um minuto."})
        try:
            size = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            size = -1
        if size <= 0 or size > MAX_BODY:
            return self.reply(400, {"ok": False, "error": "bad_request", "message": "Pedido inválido."})
        try:
            req = json.loads(UNSEAL.decrypt(base64.b64decode(self.rfile.read(size))))
            if not isinstance(req, dict):
                raise ValueError
        except Exception:
            return self.reply(400, {"ok": False, "error": "bad_request",
                                    "message": "Pedido inválido (programa de outra instalação?)."})
        try:
            return self.reply(200, handle_api(req, ip))
        except Refuse as r:
            return self.reply(200, {"ok": False, "error": r.code, "message": r.message})
        except Exception as e:  # não vaza detalhes para fora
            print(f"erro na API: {e!r}", file=sys.stderr)
            return self.reply(500, {"ok": False, "error": "internal",
                                    "message": "Erro no servidor de licenças."})


# ------------------------------------------------------------------ painel do administrador

CSRF = secrets.token_urlsafe(32)
E = html.escape

CSS = """
body{font-family:system-ui,Segoe UI,Arial,sans-serif;margin:0;background:#f4f6f9;color:#1d2433}
header{background:#0b3d91;color:#fff;padding:14px 24px;font-size:18px}
main{padding:20px 24px;max-width:1200px}
section{background:#fff;border:1px solid #dde3ec;border-radius:10px;padding:16px;margin-bottom:18px}
h2{font-size:16px;margin:0 0 12px}
table{border-collapse:collapse;width:100%;font-size:14px}
th,td{text-align:left;padding:7px 8px;border-bottom:1px solid #edf0f5;vertical-align:top}
th{color:#5a6478;font-weight:600}
input,select{padding:6px 8px;border:1px solid #c8d0dc;border-radius:6px;font-size:14px}
button{padding:6px 12px;border:0;border-radius:6px;background:#0b3d91;color:#fff;cursor:pointer;font-size:13px}
button.sec{background:#e8edf5;color:#1d2433}
button.danger{background:#c62828}
form.inline{display:inline}
.chave{font-family:Consolas,monospace;font-weight:600}
.tag{display:inline-block;padding:1px 8px;border-radius:10px;font-size:12px}
.ok{background:#e3f4e8;color:#1b6b34}.bad{background:#fde7e7;color:#a11}.warn{background:#fff4d6;color:#7a5600}
.pcs{font-size:13px;color:#4a5468}
.msg{background:#e3f4e8;border:1px solid #b8e0c4;padding:10px 14px;border-radius:8px;margin-bottom:16px}
small{color:#6a7488}
"""


def page(body, msg=""):
    m = f'<div class="msg">{msg}</div>' if msg else ""
    return f"""<!DOCTYPE html><html lang="pt-BR"><head><meta charset="utf-8">
<title>L2Remote · Licenças</title><style>{CSS}</style></head><body>
<header>L2Remote · Licenças de técnico</header><main>{m}{body}</main></body></html>"""


def hidden():
    return f'<input type="hidden" name="csrf" value="{CSRF}">'


def btn(action, lic_id, label, cls="sec", extra=""):
    return (f'<form class="inline" method="post" action="/{action}">{hidden()}'
            f'<input type="hidden" name="id" value="{lic_id}">{extra}'
            f'<button class="{cls}">{label}</button></form>')


def render_home(msg=""):
    with db() as c:
        lics = c.execute("SELECT * FROM licencas ORDER BY bloqueada, tecnico").fetchall()
        acts = c.execute("SELECT * FROM ativacoes ORDER BY ultima DESC").fetchall()
        evs = c.execute("SELECT e.*, l.tecnico FROM eventos e LEFT JOIN licencas l ON l.id = e.licenca_id "
                        "ORDER BY e.id DESC LIMIT 60").fetchall()
    by_lic = {}
    for a in acts:
        by_lic.setdefault(a["licenca_id"], []).append(a)
    now = time.time()
    rows = []
    for l in lics:
        if l["bloqueada"]:
            st = '<span class="tag bad">bloqueada</span>'
        elif l["expira"] and l["expira"] < now:
            st = '<span class="tag bad">vencida</span>'
        elif l["expira"] and l["expira"] - now < 7 * 86400:
            st = '<span class="tag warn">vence em breve</span>'
        else:
            st = '<span class="tag ok">ativa</span>'
        pcs = []
        for a in by_lic.get(l["id"], []):
            pcs.append(f'{E(a["pc"] or "?")} · ID {E(a["l2r_id"] or "?")} · visto {fmt_dt(a["ultima"])} '
                       + (f'<form class="inline" method="post" action="/remover_pc">{hidden()}'
                          f'<input type="hidden" name="aid" value="{a["id"]}">'
                          f'<button class="sec" title="Libera a vaga para outro PC">liberar troca</button></form>'))
        n = len(by_lic.get(l["id"], []))
        bloq = (btn("desbloquear", l["id"], "Desbloquear") if l["bloqueada"]
                else btn("bloquear", l["id"], "Bloquear", "danger"))
        renovar = btn("renovar", l["id"], "+30 dias", extra='<input type="hidden" name="dias" value="30">') + " " + \
            btn("renovar", l["id"], "+1 ano", extra='<input type="hidden" name="dias" value="365">')
        limite = (f'<form class="inline" method="post" action="/limite">{hidden()}'
                  f'<input type="hidden" name="id" value="{l["id"]}">'
                  f'<input type="number" name="max" min="1" max="50" value="{l["max_pcs"]}" style="width:56px"> '
                  f'<button class="sec">salvar</button></form>')
        rows.append(f"""<tr><td><b>{E(l['tecnico'])}</b><br><span class="chave">{E(l['chave'])}</span>
<br><small>{E(l['obs'])}</small></td><td>{st}</td><td>{fmt_date(l['expira'])}<br>{renovar}</td>
<td>{n} de {limite}</td><td class="pcs">{'<br>'.join(pcs) or '<small>nenhum PC ainda</small>'}</td>
<td>{bloq}</td></tr>""")
    ev_rows = "".join(
        f"<tr><td>{fmt_dt(e['ts'])}</td><td>{E(e['tecnico'] or '-')}</td><td>{E(e['tipo'])}</td>"
        f"<td>{E(e['detalhe'])}</td></tr>" for e in evs)
    body = f"""
<section><h2>Nova licença</h2>
<form method="post" action="/criar">{hidden()}
Técnico <input name="tecnico" required maxlength="60" placeholder="Nome do técnico">
Validade <select name="dias"><option value="30">1 mês</option><option value="90">3 meses</option>
<option value="365" selected>1 ano</option><option value="0">sem vencimento</option></select>
PCs <input type="number" name="max" min="1" max="50" value="1" style="width:56px">
Obs. <input name="obs" maxlength="120" placeholder="opcional">
<button>Gerar chave</button></form></section>
<section><h2>Licenças</h2><table><tr><th>Técnico / chave</th><th>Situação</th><th>Validade</th>
<th>PCs</th><th>PCs ativados</th><th></th></tr>{''.join(rows) or '<tr><td colspan=6>Nenhuma licença ainda.</td></tr>'}</table></section>
<section><h2>Últimos eventos</h2><table><tr><th>Quando</th><th>Técnico</th><th>Evento</th><th>Detalhe</th></tr>
{ev_rows}</table></section>
<small>Chave pública deste servidor (vai no programa): <span class="chave">{PUB_B64}</span></small>"""
    return page(body, msg)


class PanelHandler(BaseHTTPRequestHandler):
    server_version = "L2R"
    sys_version = ""
    timeout = 30

    def log_message(self, fmt, *args):
        pass

    def authed(self):
        h = self.headers.get("Authorization", "")
        if ADMIN_PASS and h.startswith("Basic "):
            try:
                user, _, pw = base64.b64decode(h[6:]).decode().partition(":")
            except Exception:
                user, pw = "", ""
            if hmac.compare_digest(user.encode(), ADMIN_USER.encode()) & \
                    hmac.compare_digest(pw.encode(), ADMIN_PASS.encode()):
                return True
        time.sleep(1)
        self.send_response(401)
        self.send_header("WWW-Authenticate", 'Basic realm="L2Remote", charset="UTF-8"')
        self.send_header("Content-Length", "0")
        self.end_headers()
        return False

    def send_html(self, text, code=200):
        body = text.encode()
        self.send_response(code)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if not self.authed():
            return
        if self.path != "/":
            return self.send_html(page("Página não encontrada."), 404)
        self.send_html(render_home())

    def do_POST(self):
        if not self.authed():
            return
        size = int(self.headers.get("Content-Length", "0") or 0)
        form = {k: v[0] for k, v in parse_qs(self.rfile.read(min(size, MAX_BODY)).decode()).items()}
        if not hmac.compare_digest(form.get("csrf", "").encode(), CSRF.encode()):
            return self.send_html(page("Formulário expirado. Recarregue a página."), 403)
        try:
            msg = self.action(self.path.strip("/"), form)
        except (ValueError, KeyError):
            msg = "Dados inválidos."
        self.send_html(render_home(msg))

    def action(self, name, f):
        now = int(time.time())
        with db_lock, db() as c:
            if name == "criar":
                dias = int(f.get("dias", "365"))
                tecnico = f.get("tecnico", "").strip()[:60]
                if not tecnico:
                    return "Informe o nome do técnico."
                key = new_key()
                c.execute("INSERT INTO licencas(chave, tecnico, max_pcs, expira, obs, criada) VALUES (?,?,?,?,?,?)",
                          (key, tecnico, max(1, min(50, int(f.get("max", "1")))),
                           now + dias * 86400 if dias > 0 else 0, f.get("obs", "")[:120], now))
                lic_id = c.execute("SELECT id FROM licencas WHERE chave=?", (key,)).fetchone()[0]
                log_event(c, lic_id, "criada", tecnico)
                return f'Chave criada para {E(tecnico)}: <span class="chave">{key}</span>'
            if name == "remover_pc":
                a = c.execute("SELECT * FROM ativacoes WHERE id=?", (int(f["aid"]),)).fetchone()
                if a:
                    c.execute("DELETE FROM ativacoes WHERE id=?", (a["id"],))
                    log_event(c, a["licenca_id"], "pc_liberado", f"{a['pc']} ({a['l2r_id']})")
                return "PC removido. A vaga está livre para ativar em outro computador."
            lic_id = int(f["id"])
            lic = c.execute("SELECT * FROM licencas WHERE id=?", (lic_id,)).fetchone()
            if lic is None:
                return "Licença não encontrada."
            if name == "bloquear":
                c.execute("UPDATE licencas SET bloqueada=1 WHERE id=?", (lic_id,))
                log_event(c, lic_id, "bloqueada")
                return f"{E(lic['tecnico'])} bloqueado. Novas conexões param na hora."
            if name == "desbloquear":
                c.execute("UPDATE licencas SET bloqueada=0 WHERE id=?", (lic_id,))
                log_event(c, lic_id, "desbloqueada")
                return f"{E(lic['tecnico'])} desbloqueado."
            if name == "renovar":
                dias = int(f.get("dias", "30"))
                base = max(now, lic["expira"] or now)
                c.execute("UPDATE licencas SET expira=? WHERE id=?", (base + dias * 86400, lic_id))
                log_event(c, lic_id, "renovada", f"+{dias} dias")
                return f"Licença de {E(lic['tecnico'])} renovada até {fmt_date(base + dias * 86400)}."
            if name == "limite":
                m = max(1, min(50, int(f.get("max", "1"))))
                c.execute("UPDATE licencas SET max_pcs=? WHERE id=?", (m, lic_id))
                log_event(c, lic_id, "limite_pcs", str(m))
                return f"Limite de {E(lic['tecnico'])} agora é {m} PC(s)."
        return "Ação desconhecida."


def main():
    if len(sys.argv) > 1 and sys.argv[1] == "chave":
        print(PUB_B64)
        return
    if not ADMIN_PASS or len(ADMIN_PASS) < 12:
        sys.exit("Defina L2R_ADMIN_SENHA (12+ caracteres) no .env.")
    init_db()
    api = ThreadingHTTPServer(("0.0.0.0", API_PORT), ApiHandler)
    panel = ThreadingHTTPServer((PANEL_BIND, PANEL_PORT), PanelHandler)
    threading.Thread(target=panel.serve_forever, daemon=True).start()
    print(f"L2Remote licenças: API :{API_PORT}, painel :{PANEL_PORT}. Chave pública: {PUB_B64}", flush=True)
    api.serve_forever()


if __name__ == "__main__":
    main()
L2R_EOF_MARK
cat > Dockerfile <<'L2R_EOF_MARK'
# Serviço de licenças do L2Remote (API para os técnicos + painel do administrador).
FROM python:3.12-slim-bookworm
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
COPY requirements.txt /app/requirements.txt
RUN pip install --no-cache-dir --require-hashes --only-binary=:all: -r /app/requirements.txt \
    && useradd --system --uid 10001 --home /data l2r
COPY app.py /app/app.py
USER l2r
WORKDIR /data
EXPOSE 21114 21120
CMD ["python", "-I", "/app/app.py"]
L2R_EOF_MARK
cat > requirements.txt <<'L2R_EOF_MARK'
# Instalado com: pip install --require-hashes --only-binary=:all: -r requirements.txt
pynacl==1.6.2 \
    --hash=sha256:22de65bb9010a725b0dac248f353bb072969c94fa8d6b1f34b87d7953cf7bbe4 \
    --hash=sha256:8a66d6fb6ae7661c58995f9c6435bda2b1e68b54b598a6a10247bfcdadac996c \
    --hash=sha256:c8a231e36ec2cab018c4ad4358c386e36eede0319a0c41fed24f840b1dac59f6
cffi==2.1.1 \
    --hash=sha256:c1453022f490d2459a11819d83ad1d586e9ff65a12ac3e705ffebd46d3685dcf
pycparser==3.12 \
    --hash=sha256:a076f3f489b39b43ed13563a1dafe42447445bec2e294154ec5c57fcdda4c85e
L2R_EOF_MARK
cat > docker-compose.yml <<'L2R_EOF_MARK'
# Serviço de licenças do L2Remote. Projeto separado (l2remote-licenca) para não mexer
# no hbbs/hbbr. Fica em /opt/l2remote/licenca na VPS.
services:
  licenca:
    container_name: l2r-licenca
    build: .
    image: l2remote-licenca:local
    environment:
      - L2R_ADMIN_SENHA=${L2R_ADMIN_SENHA}
    volumes:
      - ./data:/data
    ports:
      - "21114:21114"            # API dos técnicos (pedidos cifrados, respostas assinadas)
      - "127.0.0.1:21120:21120"  # painel: só pela própria VPS (túnel SSH)
    read_only: true
    tmpfs:
      - /tmp
    cap_drop:
      - ALL
    security_opt:
      - no-new-privileges:true
    restart: unless-stopped
L2R_EOF_MARK
if ! grep -q '^L2R_ADMIN_SENHA=' .env 2>/dev/null; then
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

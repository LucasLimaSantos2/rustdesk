# L2Remote (L2R)

Programa de suporte remoto da L2Automate, baseado no [RustDesk](https://github.com/rustdesk/rustdesk) (AGPL-3.0).

## Como funciona
- **Servidor próprio**: `remote.l2automate.com.br` (VPS, containers `l2r-id` e `l2r-relay` em `/opt/l2remote`).
- **Marca**: `l2remote/branding.py` aplica nome, ícones, servidor e chave pública no momento do build.
  O código original do RustDesk não é alterado no git, o que facilita puxar atualizações.
- **Build**: workflow `.github/workflows/l2remote-windows.yml` gera `L2Remote.exe` e publica em
  Releases (tag `l2remote-latest`).

## Consentimento
O PC acessado sempre mostra a janela de sessão ativa, com botão para desconectar.
Não altere isso: o programa é para assistência técnica legítima.

## Trocar servidor ou chave
Edite `SERVER` e `PUB_KEY` em `l2remote/branding.py` (ou use as variáveis `L2R_SERVER` / `L2R_PUB_KEY`).

## Licença
Por ser derivado do RustDesk (AGPL-3.0), o código-fonte das modificações deve ficar disponível
para quem recebe o programa. Este repositório público cumpre isso.

## Servidor
Os arquivos de instalação ficam em `l2remote/servidor/` (`instalar.sh`, `comando-vps.sh`, `docker-compose.yml`).
- hbbs/hbbr rodam com `-k _` (exigem a chave do servidor) e a imagem é fixada por versão + digest.
- Portas abertas: TCP 21115-21117 e UDP 21116. As portas WebSocket 21118/21119 ficam fechadas.
- Faça backup criptografado de `/opt/l2remote/data/id_ed25519` fora da VPS.

## Licença de técnico
- **Sem licença** o L2Remote só recebe acesso (modo cliente, grátis). **Com licença** ativa, libera Conectar.
- O técnico digita a chave `L2R-XXXX-XXXX-XXXX` na tela inicial. O programa envia a chave e a impressão
  digital do PC (MachineGuid, serial da placa-mãe, UUID da BIOS, serial do disco, em SHA-256) cifradas para o
  servidor de licenças, que devolve um token assinado (Ed25519) preso àquele PC. O token vale 7 dias sem
  falar com o servidor; o programa revalida a cada 6 horas.
- **Bloqueio duplo**: a cada conexão o técnico pede ao servidor um ticket assinado para o PC de destino
  (vale 10 minutos). O PC acessado confere o ticket e recusa quem não tem licença. Bloquear uma chave no
  painel impede novas conexões na hora, e editar o programa do técnico não contorna isso.
- Código: `src/l2r_license.rs` (cliente), `flutter/lib/desktop/widgets/l2r_license.dart` (tela),
  `l2remote/servidor/licenca/` (serviço + painel).
- A licença só liga quando `L2R_LICENSE_PUB_KEY` (em `branding.py` ou variável do build) tem a chave pública
  do servidor de licenças. Vazia, o programa funciona como antes.

### Instalar o serviço de licenças na VPS
1. Cole o conteúdo de `l2remote/servidor/comando-licenca.sh` no terminal da VPS (como root). Ele cria
   `/opt/l2remote/licenca` (projeto docker `l2remote-licenca`, container `l2r-licenca`) sem mexer no hbbs/hbbr.
2. Libere **TCP 21114** no firewall. A porta 21120 (painel) fica presa em 127.0.0.1.
3. Guarde a senha do painel que aparece no fim e faça backup de `/opt/l2remote/licenca/data/licenca_ed25519`.
4. Coloque a chave pública mostrada em `LICENSE_PUB_KEY` do `branding.py` e gere um novo build.

### Abrir o painel
No seu PC (Windows 10/11 já tem `ssh`):
```
ssh -L 8080:127.0.0.1:21120 root@remote.l2automate.com.br
```
Deixe a janela aberta e acesse http://localhost:8080 (usuário `admin`, senha do passo 3). Ali você cria
chaves (validade e número de PCs), renova, bloqueia e usa "liberar troca" para o técnico ativar em outro PC.

Se mudar algo em `licenca/`, rode `python3 l2remote/servidor/licenca/gerar-comando.py` para atualizar o
`comando-licenca.sh`.

## Build e assinatura
- Ações de terceiros ficam fixadas por SHA (inclusive a de assinatura do SSL.com).
- Arquivos baixados no build (engine do Flutter, usbmmidd) têm SHA-256 conferido. Se mudarem, o build
  falha; atualize o hash em `env` do workflow só depois de conferir o arquivo novo.

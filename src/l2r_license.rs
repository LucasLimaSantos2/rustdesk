//! Licença de técnico do L2Remote.
//!
//! - Sem licença o programa só recebe acesso (modo cliente, grátis).
//! - Com uma chave `L2R-XXXX-XXXX-XXXX` ativada, o técnico pode controlar outros PCs.
//!
//! Como funciona:
//! 1. A ativação envia chave + impressão digital do PC ao servidor de licenças. O pedido vai
//!    cifrado (sealed box) para a chave pública do servidor, então ninguém no caminho lê a chave.
//! 2. O servidor devolve um token assinado (Ed25519) preso àquele PC. O programa só confere a
//!    assinatura e funciona até `GRACE` sem falar com o servidor (tolerância offline).
//! 3. A cada conexão o técnico pede ao servidor um "ticket" assinado para aquele PC de destino.
//!    O PC acessado confere o ticket e recusa quem não tem licença ativa (`check_incoming`).
//!    Assim uma chave bloqueada no painel para de abrir conexões novas na hora, e editar o
//!    programa do técnico não adianta, porque quem confere é o PC acessado.
//!
//! Se `LICENSE_PUB_KEY` estiver vazio (build sem a marca L2Remote), nada disso é aplicado.

use base::message_proto::{message, Message};
use hbb_common::{
    bail,
    tokio,
    config::Config,
    log, serde_json,
    sodiumoxide::crypto::{sealedbox, sign},
    ResultType,
};
use serde_derive::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    sync::{Mutex, OnceLock},
    time::{Duration, SystemTime, UNIX_EPOCH},
};

/// Chave pública Ed25519 (base64) do servidor de licenças. Preenchida por `l2remote/branding.py`.
pub const LICENSE_PUB_KEY: &str = "";
/// Endereço do servidor de licenças. Preenchido por `l2remote/branding.py`.
pub const LICENSE_URL: &str = "";

const STATE_FILE: &str = "L2Remote_licenca.json";
/// Revalida com o servidor quando a última checagem tem mais que isto.
const REVALIDATE_AFTER: u64 = 6 * 3600;
/// Folga de relógio aceita entre o PC do técnico, o servidor e o PC acessado.
const CLOCK_SKEW: u64 = 5 * 60;

static STATE_LOCK: Mutex<()> = Mutex::new(());

pub fn enabled() -> bool {
    !LICENSE_PUB_KEY.is_empty() && !LICENSE_URL.is_empty()
}

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or_default()
}

fn server_pk() -> ResultType<sign::PublicKey> {
    let bytes = crate::common::decode64(LICENSE_PUB_KEY)?;
    match sign::PublicKey::from_slice(&bytes) {
        Some(pk) => Ok(pk),
        None => bail!("chave pública de licença inválida"),
    }
}

/// Confere a assinatura do servidor e devolve o JSON assinado.
fn open_signed(b64: &str) -> ResultType<serde_json::Value> {
    let signed = crate::common::decode64(b64.trim())?;
    let payload = match sign::verify(&signed, &server_pk()?) {
        Ok(p) => p,
        Err(_) => bail!("assinatura inválida"),
    };
    Ok(serde_json::from_slice(&payload)?)
}

// ---------------------------------------------------------------- impressão digital do PC

/// Hash (hex) que identifica este computador: MachineGuid do Windows, serial da placa-mãe,
/// UUID da BIOS e serial do disco 0. O MAC fica de fora de propósito: muda com VPN, Wi-Fi,
/// dock USB, e travaria a licença à toa.
pub fn fingerprint() -> String {
    static FP: OnceLock<String> = OnceLock::new();
    FP.get_or_init(|| {
        let mut h = Sha256::new();
        h.update(b"L2R-FP-v1|");
        h.update(hbb_common::get_uuid());
        for part in hardware_ids() {
            h.update(b"|");
            h.update(part.trim().as_bytes());
        }
        hex_lower(&h.finalize())
    })
    .clone()
}

fn hex_lower(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

#[cfg(windows)]
fn hardware_ids() -> Vec<String> {
    use std::os::windows::process::CommandExt;
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;
    let script = "$ErrorActionPreference='SilentlyContinue';\
        (Get-CimInstance Win32_BaseBoard).SerialNumber;\
        (Get-CimInstance Win32_ComputerSystemProduct).UUID;\
        (Get-CimInstance Win32_DiskDrive | Where-Object { $_.Index -eq 0 }).SerialNumber";
    match std::process::Command::new("powershell.exe")
        .args(["-NoProfile", "-NonInteractive", "-Command", script])
        .creation_flags(CREATE_NO_WINDOW)
        .output()
    {
        Ok(out) => String::from_utf8_lossy(&out.stdout)
            .lines()
            .map(|l| l.trim().to_owned())
            .filter(|l| !l.is_empty())
            .collect(),
        Err(e) => {
            log::warn!("L2R: não foi possível ler os IDs de hardware: {e}");
            vec![]
        }
    }
}

#[cfg(not(windows))]
fn hardware_ids() -> Vec<String> {
    vec![]
}

// ---------------------------------------------------------------- estado local

#[derive(Serialize, Deserialize, Default, Clone)]
struct State {
    #[serde(default)]
    key: String,
    #[serde(default)]
    token: String,
    #[serde(default)]
    last_check: u64,
    #[serde(default)]
    last_error: String,
}

fn load() -> State {
    std::fs::read(Config::path(STATE_FILE))
        .ok()
        .and_then(|b| serde_json::from_slice(&b).ok())
        .unwrap_or_default()
}

fn save(s: &State) {
    match serde_json::to_vec(s) {
        Ok(b) => {
            if let Err(e) = std::fs::write(Config::path(STATE_FILE), b) {
                log::error!("L2R: falha ao salvar a licença: {e}");
            }
        }
        Err(e) => log::error!("L2R: falha ao serializar a licença: {e}"),
    }
}

/// Situação da licença para a tela.
#[derive(Serialize, Default)]
pub struct Status {
    /// Licenciamento ligado neste build.
    pub enabled: bool,
    /// Pode controlar outros PCs.
    pub licensed: bool,
    pub tech: String,
    /// Validade da licença (unix), 0 = sem validade.
    pub expires: u64,
    /// Chave mascarada, ex.: L2R-ABCD-****-****.
    pub key: String,
    pub error: String,
    pub fingerprint: String,
}

fn token_ok(token: &str) -> Option<serde_json::Value> {
    if token.is_empty() {
        return None;
    }
    let v = open_signed(token).ok()?;
    let t = now();
    let ok = v["typ"] == "act"
        && v["fp"].as_str() == Some(fingerprint().as_str())
        && v["until"].as_u64().unwrap_or(0) > t
        && v["exp"].as_u64().map_or(false, |e| e == 0 || e > t);
    ok.then_some(v)
}

fn mask(key: &str) -> String {
    let parts: Vec<&str> = key.split('-').collect();
    if parts.len() == 4 {
        format!("{}-{}-****-****", parts[0], parts[1])
    } else {
        String::new()
    }
}

pub fn status() -> Status {
    if !enabled() {
        return Status {
            enabled: false,
            licensed: true,
            ..Default::default()
        };
    }
    let s = load();
    let mut st = Status {
        enabled: true,
        key: mask(&s.key),
        error: s.last_error.clone(),
        fingerprint: fingerprint(),
        ..Default::default()
    };
    if let Some(v) = token_ok(&s.token) {
        st.licensed = true;
        st.tech = v["tech"].as_str().unwrap_or_default().to_owned();
        st.expires = v["exp"].as_u64().unwrap_or(0);
    }
    st
}

/// O técnico pode iniciar conexões?
pub fn can_connect() -> bool {
    !enabled() || token_ok(&load().token).is_some()
}

// ---------------------------------------------------------------- servidor

#[derive(Deserialize)]
struct Reply {
    ok: bool,
    #[serde(default)]
    error: String,
    #[serde(default)]
    message: String,
    #[serde(default)]
    token: String,
    #[serde(default)]
    ticket: String,
}

fn sealed_request(mut body: serde_json::Value) -> ResultType<String> {
    body["ts"] = now().into();
    body["fp"] = fingerprint().into();
    let pk = match sign::ed25519::to_curve25519_pk(&server_pk()?) {
        Ok(pk) => pk,
        Err(_) => bail!("chave pública de licença inválida"),
    };
    let sealed = sealedbox::seal(&serde_json::to_vec(&body)?, &pk);
    Ok(crate::common::encode64(sealed))
}

fn endpoint() -> String {
    format!("{}/api/v1/l2r", LICENSE_URL.trim_end_matches('/'))
}

fn parse_reply(status: u16, text: &str) -> ResultType<Reply> {
    match serde_json::from_str::<Reply>(text) {
        Ok(r) => Ok(r),
        Err(_) => bail!("resposta inesperada do servidor de licenças (HTTP {status})"),
    }
}

fn call_blocking(body: serde_json::Value) -> ResultType<Reply> {
    let client = reqwest::blocking::Client::builder()
        .timeout(Duration::from_secs(15))
        .build()?;
    let resp = client
        .post(endpoint())
        .header("Content-Type", "text/plain")
        .body(sealed_request(body)?)
        .send()?;
    let status = resp.status().as_u16();
    parse_reply(status, &resp.text()?)
}

async fn call_async(body: serde_json::Value) -> ResultType<Reply> {
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(10))
        .build()?;
    let resp = client
        .post(endpoint())
        .header("Content-Type", "text/plain")
        .body(sealed_request(body)?)
        .send()
        .await?;
    let status = resp.status().as_u16();
    parse_reply(status, &resp.text().await?)
}

fn pc_name() -> String {
    crate::common::hostname()
}

/// Ativa a chave neste PC. Devolve a mensagem de erro em pt-BR, se houver.
pub fn activate(key: &str) -> Result<(), String> {
    if !enabled() {
        return Ok(());
    }
    let key = key.trim().to_uppercase();
    let _g = STATE_LOCK.lock().unwrap();
    let reply = call_blocking(serde_json::json!({
        "op": "activate", "key": key, "name": pc_name(), "id": Config::get_id(),
    }))
    .map_err(|e| format!("Não foi possível falar com o servidor de licenças: {e}"))?;
    if !reply.ok {
        return Err(reply.message);
    }
    if token_ok(&reply.token).is_none() {
        return Err("O servidor devolveu um token inválido para este PC.".to_owned());
    }
    save(&State {
        key,
        token: reply.token,
        last_check: now(),
        last_error: String::new(),
    });
    Ok(())
}

/// Revalida com o servidor se a última checagem for antiga (ou se `force`).
/// Erro de rede mantém o token atual (tolerância offline); bloqueio ou chave vencida o apaga.
pub fn revalidate(force: bool) {
    if !enabled() {
        return;
    }
    let _g = STATE_LOCK.lock().unwrap();
    let mut s = load();
    if s.key.is_empty() || (!force && now().saturating_sub(s.last_check) < REVALIDATE_AFTER) {
        return;
    }
    match call_blocking(serde_json::json!({
        "op": "validate", "key": s.key, "name": pc_name(), "id": Config::get_id(),
    })) {
        Ok(r) if r.ok && token_ok(&r.token).is_some() => {
            s.token = r.token;
            s.last_error.clear();
            s.last_check = now();
        }
        Ok(r) if !r.ok => {
            log::warn!("L2R: licença recusada: {}", r.error);
            s.token.clear();
            s.last_error = r.message;
            s.last_check = now();
        }
        Ok(_) => log::warn!("L2R: token inválido recebido na revalidação"),
        Err(e) => log::info!("L2R: servidor de licenças fora do ar, mantendo token: {e}"),
    }
    save(&s);
}

/// Pede ao servidor o ticket que autoriza esta conexão até o PC `to`.
pub async fn fetch_ticket(to: &str) -> Result<Vec<u8>, String> {
    if !enabled() {
        return Ok(vec![]);
    }
    // A primeira leitura da impressão digital roda o PowerShell: fora do runtime async.
    let s = tokio::task::spawn_blocking(|| {
        let s = load();
        let ok = !s.key.is_empty() && token_ok(&s.token).is_some();
        ok.then_some(s)
    })
    .await
    .map_err(|e| e.to_string())?
    .ok_or_else(|| "Este PC não tem uma licença de técnico ativa do L2Remote.".to_owned())?;
    let reply = call_async(serde_json::json!({
        "op": "ticket", "key": s.key, "from": Config::get_id(), "to": to,
    }))
    .await
    .map_err(|e| format!("Não foi possível falar com o servidor de licenças: {e}"))?;
    if !reply.ok {
        return Err(reply.message);
    }
    crate::common::decode64(reply.ticket.trim())
        .map_err(|_| "Ticket de conexão inválido.".to_owned())
}

/// Lado do técnico: anexa o ticket ao pedido de login. Sem licença válida, a conexão para aqui
/// com a mensagem do servidor, em vez de chegar ao PC acessado e ser recusada lá.
pub async fn attach_ticket(mut msg: Message) -> ResultType<Message> {
    if !enabled() {
        return Ok(msg);
    }
    if let Some(message::Union::LoginRequest(lr)) = msg.union.as_mut() {
        match fetch_ticket(&lr.username).await {
            Ok(ticket) => lr.l2r_ticket = ticket.into(),
            Err(e) => bail!(e),
        }
    }
    Ok(msg)
}

/// Lado do PC acessado: confere o ticket enviado no pedido de login.
/// `from` é o ID de quem conecta, como veio no pedido de login.
pub fn check_incoming(ticket: &[u8], from: &str) -> Result<(), &'static str> {
    if !enabled() {
        return Ok(());
    }
    const DENY: &str = "Conexão recusada: o técnico não tem licença ativa do L2Remote.";
    if ticket.is_empty() {
        return Err(DENY);
    }
    let pk = server_pk().map_err(|_| DENY)?;
    let payload = sign::verify(ticket, &pk).map_err(|_| DENY)?;
    let v: serde_json::Value = serde_json::from_slice(&payload).map_err(|_| DENY)?;
    let from = from.split('@').next().unwrap_or_default();
    let t = now();
    let iat = v["iat"].as_u64().unwrap_or(u64::MAX);
    let exp = v["exp"].as_u64().unwrap_or(0);
    if v["typ"] != "tkt"
        || v["from"].as_str() != Some(from)
        || v["to"].as_str() != Some(Config::get_id().as_str())
    {
        return Err(DENY);
    }
    if iat > t + CLOCK_SKEW || t > exp + CLOCK_SKEW {
        return Err("Conexão recusada: ticket de licença vencido. Confira a data e hora dos dois PCs.");
    }
    log::info!(
        "L2R: conexão de técnico licenciado {} (licença {})",
        v["tech"].as_str().unwrap_or_default(),
        v["lic"]
    );
    Ok(())
}

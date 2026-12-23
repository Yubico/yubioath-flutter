use std::collections::BTreeMap;
use std::str::FromStr;
use std::sync::atomic::AtomicBool;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use serde_json::{Value, json};
use sha2::Digest;

use x509_cert::Certificate;
use x509_cert::builder::{Builder, CertificateBuilder, RequestBuilder, profile::BuilderProfile};
use x509_cert::der::{Decode, Encode, EncodePem, pem::LineEnding};
use x509_cert::name::Name;
use x509_cert::serial_number::SerialNumber;
use x509_cert::spki::SubjectPublicKeyInfoOwned;
use x509_cert::time::Validity;

use yubikit::keys::{PrivateKey, PublicKey};
use yubikit::piv::{
    HashAlgorithm, KeyType, ManagementKey, ManagementKeyType, ObjectId, PinPolicy, PivError,
    PivPin, PivSession, PivSignature, PivSigner, Slot, TouchPolicy,
};
use yubikit::piv_util::{
    TAG_PIVMAN_KEY, get_pivman_data, get_pivman_protected_data, has_stored_key, pivman_set_mgm_key,
};
use yubikit::smartcard::ScpKeyParams;
use yubikit::smartcard::SmartCardConnection;

use crate::connection::SharedConn;
use crate::devices::info_to_json;
use crate::error::{RpcError, RpcResponse};
use crate::management::ReadDeviceInfo;
use crate::rpc::{RpcNode, SignalFn};
use crate::util::version_to_json;

type SharedPivSession = Arc<Mutex<Option<PivSession<Box<dyn SmartCardConnection + Send>>>>>;
type SharedPinAttempts = Arc<Mutex<PinAttempts>>;
type KeyCertPair = (Option<Vec<u8>>, Option<Vec<u8>>);

struct PinAttempts {
    remaining: u32,
    total: u32,
}

impl PinAttempts {
    fn new(
        session: &mut PivSession<Box<dyn SmartCardConnection + Send>>,
    ) -> Result<Self, PivError> {
        match session.get_pin_metadata() {
            Ok(metadata) => Ok(Self {
                remaining: metadata.attempts_remaining,
                total: metadata.total_attempts,
            }),
            Err(PivError::NotSupported(_)) => {
                let remaining = session.get_pin_attempts()?;
                // Older firmware cannot report the configured maximum. Use the default
                // unless a larger retry count has been observed.
                Ok(Self {
                    remaining,
                    total: remaining.max(3),
                })
            }
            Err(e) => Err(e),
        }
    }

    fn verify_pin(
        &mut self,
        session: &mut PivSession<Box<dyn SmartCardConnection + Send>>,
        pin: &PivPin,
    ) -> Result<(), PivError> {
        let result = session.verify_pin(pin);
        match &result {
            Ok(()) => self.remaining = self.total,
            Err(PivError::InvalidPin(remaining)) => self.remaining = *remaining,
            _ => {}
        }
        result
    }
}

pub struct PivNode {
    session: SharedPivSession,
    conn: SharedConn<Box<dyn SmartCardConnection + Send>>,
    scp_params: Option<ScpKeyParams>,
    authenticated: bool,
    pin_attempts: SharedPinAttempts,
    pivman_data: Vec<(u32, Vec<u8>)>,
}

impl PivNode {
    pub fn new(
        connection: Box<dyn SmartCardConnection + Send>,
        conn: SharedConn<Box<dyn SmartCardConnection + Send>>,
        scp_params: Option<&ScpKeyParams>,
    ) -> Result<Self, RpcError> {
        let result = if let Some(scp) = scp_params {
            PivSession::new_with_scp(connection, scp)
        } else {
            PivSession::new(connection)
        };
        match result {
            Ok(mut session) => {
                let (pin_attempts, pivman_data) = match PinAttempts::new(&mut session)
                    .and_then(|attempts| get_pivman_data(&mut session).map(|data| (attempts, data)))
                {
                    Ok(state) => state,
                    Err(e) => {
                        *conn.lock().unwrap() = Some(session.into_connection());
                        return Err(RpcError::new("device-error", format!("{e}")));
                    }
                };
                Ok(Self {
                    session: Arc::new(Mutex::new(Some(session))),
                    conn,
                    scp_params: scp_params.cloned(),
                    authenticated: false,
                    pin_attempts: Arc::new(Mutex::new(pin_attempts)),
                    pivman_data,
                })
            }
            Err((e, c)) => {
                *conn.lock().unwrap() = Some(c);
                Err(RpcError::new("session-error", format!("{e}")))
            }
        }
    }

    /// Re-read device info over management, as PIV state affects FIPS status.
    /// Reselecting PIV drops PIN and management key authentication, so the
    /// caller must restore whatever it can afterwards.
    fn refreshed_info(&mut self) -> Value {
        let Some(session) = self.session.lock().unwrap().take() else {
            return Value::Null;
        };
        let (info, conn) = session.into_connection().read_device_info();
        let reopened = match &self.scp_params {
            Some(scp) => PivSession::new_with_scp(conn, scp),
            None => PivSession::new(conn),
        };
        match reopened {
            Ok(session) => *self.session.lock().unwrap() = Some(session),
            Err((e, conn)) => {
                log::warn!("Failed to reopen PIV after refreshing device info: {e}");
                *self.conn.lock().unwrap() = Some(conn);
            }
        }
        self.authenticated = false;
        info.as_ref().map(info_to_json).unwrap_or(Value::Null)
    }

    /// Restore PIN verification lost by [`Self::refreshed_info`].
    fn reverify_pin(&self, pin: &PivPin) {
        if let Some(session) = self.session.lock().unwrap().as_mut()
            && let Err(e) = self.pin_attempts.lock().unwrap().verify_pin(session, pin)
        {
            log::warn!("Failed to re-verify PIV PIN after refreshing device info: {e}");
        }
    }

    fn fetch_data(
        session: &mut PivSession<Box<dyn SmartCardConnection + Send>>,
        pin_attempts: &mut PinAttempts,
        pivman: &[(u32, Vec<u8>)],
    ) -> Value {
        let version = session.version();
        let stored_key = has_stored_key(pivman);

        let supports_bio = session.get_bio_metadata().is_ok();

        // Read CHUID and CCC objects
        let chuid = session.get_object(ObjectId::Chuid).ok().map(hex::encode);
        let ccc = session
            .get_object(ObjectId::Capability)
            .ok()
            .map(hex::encode);

        let mut data = json!({
            "version": version_to_json(&version),
            "stored_key": stored_key,
            "supports_bio": supports_bio,
            "chuid": chuid,
            "ccc": ccc,
        });

        match session.get_pin_metadata() {
            Ok(pin_md) => {
                let puk_md = session.get_puk_metadata().ok();
                let mgm_md = session.get_management_key_metadata().ok();
                pin_attempts.remaining = pin_md.attempts_remaining;
                pin_attempts.total = pin_md.total_attempts;
                data["pin_attempts"] = json!(pin_md.attempts_remaining);
                data["metadata"] = json!({
                    "pin_metadata": {
                        "attempts_remaining": pin_md.attempts_remaining,
                        "total_attempts": pin_md.total_attempts,
                        "default_value": pin_md.default_value,
                    },
                    "puk_metadata": puk_md.map(|m| json!({
                        "attempts_remaining": m.attempts_remaining,
                        "total_attempts": m.total_attempts,
                        "default_value": m.default_value,
                    })),
                    "management_key_metadata": mgm_md.map(|m| json!({
                        "key_type": m.key_type as u8,
                        "touch_policy": m.touch_policy as u8,
                        "default_value": m.default_value,
                    })),
                });
            }
            Err(PivError::NotSupported(_)) => {
                match session.get_pin_attempts() {
                    Ok(attempts) => {
                        pin_attempts.remaining = attempts;
                        pin_attempts.total = pin_attempts.total.max(attempts);
                    }
                    Err(PivError::NotSupported(_)) => {
                        // Older firmware cannot report retries while the PIN is verified.
                        log::debug!("Using cached PIV PIN attempts for verified session");
                    }
                    Err(e) => log::warn!("Failed to read PIV PIN attempts: {e}"),
                }
                data["pin_attempts"] = json!(pin_attempts.remaining);
                data["metadata"] = json!(null);
            }
            Err(e) => {
                log::warn!("Failed to read PIV PIN metadata: {e}");
                data["pin_attempts"] = json!(pin_attempts.remaining);
                data["metadata"] = json!(null);
            }
        }

        data
    }
}

impl RpcNode for PivNode {
    fn prepare_get(&mut self) -> Result<(), RpcError> {
        if let Some(session) = self.session.lock().unwrap().as_mut() {
            // Read fallible metadata before the infallible get_data snapshot.
            self.pivman_data = get_pivman_data(session)
                .map_err(|e| RpcError::new("device-error", e.to_string()))?;
        }
        Ok(())
    }

    fn get_data(&self) -> Value {
        let mut session_guard = self.session.lock().unwrap();
        let mut data = if let Some(ref mut session) = *session_guard {
            Self::fetch_data(
                session,
                &mut self.pin_attempts.lock().unwrap(),
                &self.pivman_data,
            )
        } else {
            json!({})
        };
        data["authenticated"] = json!(self.authenticated);
        data
    }

    fn list_actions(&self) -> Vec<&'static str> {
        let mut actions = vec![
            "verify_pin",
            "change_pin",
            "change_puk",
            "unblock_pin",
            "reset",
            "validate_rfc4514",
            "authenticate",
        ];
        if self.authenticated {
            actions.push("set_key");
        }
        actions
    }

    fn list_children(&mut self) -> BTreeMap<String, Value> {
        let mut children = BTreeMap::new();
        children.insert("slots".to_string(), json!({}));
        children
    }

    fn call_action(
        &mut self,
        action: &str,
        params: &Value,
        _signal: SignalFn,
        _cancel: &AtomicBool,
    ) -> Result<RpcResponse, RpcError> {
        let result = self._call_action(action, params);
        // Wrap SW=0x6982 (Security Condition Not Satisfied) as auth-required,
        // matching Python's PivNode.__call__() behavior.
        result.map_err(|e| {
            if is_security_condition_error(&e) {
                RpcError::auth_required()
            } else {
                e
            }
        })
    }

    fn create_child(&mut self, name: &str) -> Result<Box<dyn RpcNode>, RpcError> {
        match name {
            "slots" => Ok(Box::new(SlotsNode::new(
                self.session.clone(),
                self.pin_attempts.clone(),
            ))),
            _ => Err(RpcError::no_such_node(name)),
        }
    }

    fn close(&mut self) {
        if let Some(session) = self.session.lock().unwrap().take() {
            let conn = session.into_connection();
            *self.conn.lock().unwrap() = Some(conn);
        }
    }

    fn action_closes_child(&self, action: &str) -> bool {
        !matches!(action, "validate_rfc4514")
    }
}

impl PivNode {
    fn _call_action(&mut self, action: &str, params: &Value) -> Result<RpcResponse, RpcError> {
        match action {
            "verify_pin" => {
                let pin = params
                    .get("pin")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| RpcError::invalid_params("Missing pin"))?;
                let mut session_guard = self.session.lock().unwrap();
                let session = session_guard.as_mut().unwrap();
                let piv_pin =
                    PivPin::new(pin).map_err(|e| RpcError::invalid_params(format!("{e}")))?;
                self.pin_attempts
                    .lock()
                    .unwrap()
                    .verify_pin(session, &piv_pin)
                    .map_err(handle_pin_error)?;

                // Try to auto-authenticate with stored management key
                self.pivman_data = get_pivman_data(session)
                    .map_err(|e| RpcError::new("device-error", e.to_string()))?;
                if has_stored_key(&self.pivman_data) {
                    let prot = get_pivman_protected_data(session)
                        .map_err(|e| RpcError::new("device-error", e.to_string()))?;
                    if let Some((_, key)) = prot.iter().rfind(|(t, _)| *t == TAG_PIVMAN_KEY) {
                        match ManagementKey::new(session.management_key_type(), key)
                            .and_then(|key| session.authenticate(&key))
                        {
                            Ok(()) => self.authenticated = true,
                            Err(e) => log::warn!("Failed to authenticate with stored PIV key: {e}"),
                        }
                        // Re-verify PIN so it was the last operation
                        self.pin_attempts
                            .lock()
                            .unwrap()
                            .verify_pin(session, &piv_pin)
                            .map_err(handle_pin_error)?;
                    }
                }

                Ok(RpcResponse::new(json!({
                    "status": true,
                    "authenticated": self.authenticated,
                })))
            }
            "authenticate" => {
                let key_hex = params
                    .get("key")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| RpcError::invalid_params("Missing key"))?;
                let key_bytes = hex::decode(key_hex)
                    .map_err(|_| RpcError::invalid_params("Invalid hex key"))?;
                let mut session_guard = self.session.lock().unwrap();
                let session = session_guard.as_mut().unwrap();

                let mgmt_key = ManagementKey::new(session.management_key_type(), &key_bytes)
                    .map_err(|e| RpcError::invalid_params(format!("{e}")))?;
                match session.authenticate(&mgmt_key) {
                    Ok(()) => {
                        self.authenticated = true;
                        Ok(RpcResponse::new(json!({ "status": true })))
                    }
                    Err(_) => Ok(RpcResponse::new(json!({ "status": false }))),
                }
            }
            "set_key" => {
                let key_hex = params
                    .get("key")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| RpcError::invalid_params("Missing key"))?;
                let key = hex::decode(key_hex)
                    .map_err(|_| RpcError::invalid_params("Invalid hex key"))?;
                let key_type_val = params
                    .get("key_type")
                    .and_then(|v| v.as_u64())
                    .unwrap_or(ManagementKeyType::Tdes as u64);
                let key_type = ManagementKeyType::from_u8(key_type_val as u8)
                    .unwrap_or(ManagementKeyType::Tdes);
                let store_key = params
                    .get("store_key")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);

                let mut session_guard = self.session.lock().unwrap();
                let session = session_guard.as_mut().unwrap();
                pivman_set_mgm_key(session, key_type, &key, false, store_key)
                    .map_err(|e| RpcError::new("device-error", e.to_string()))?;
                drop(session_guard);
                let info = self.refreshed_info();
                if let Some(session) = self.session.lock().unwrap().as_mut()
                    && let Ok(mgmt_key) = ManagementKey::new(key_type, &key)
                    && session.authenticate(&mgmt_key).is_ok()
                {
                    self.authenticated = true;
                }
                Ok(RpcResponse::with_flags(
                    json!({ "info": info }),
                    vec!["device_info"],
                ))
            }
            "change_pin" => {
                let pin = params
                    .get("pin")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| RpcError::invalid_params("Missing pin"))?;
                let new_pin = params
                    .get("new_pin")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| RpcError::invalid_params("Missing new_pin"))?;
                let mut session_guard = self.session.lock().unwrap();
                let session = session_guard.as_mut().unwrap();
                let old_piv_pin =
                    PivPin::new(pin).map_err(|e| RpcError::invalid_params(format!("{e}")))?;
                let new_piv_pin =
                    PivPin::new(new_pin).map_err(|e| RpcError::invalid_params(format!("{e}")))?;
                session
                    .change_pin(&old_piv_pin, &new_piv_pin)
                    .map_err(handle_pin_error)?;
                drop(session_guard);
                let info = self.refreshed_info();
                self.reverify_pin(&new_piv_pin);
                Ok(RpcResponse::with_flags(
                    json!({ "info": info }),
                    vec!["device_info"],
                ))
            }
            "change_puk" => {
                let puk = params
                    .get("puk")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| RpcError::invalid_params("Missing puk"))?;
                let new_puk = params
                    .get("new_puk")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| RpcError::invalid_params("Missing new_puk"))?;
                let mut session_guard = self.session.lock().unwrap();
                let session = session_guard.as_mut().unwrap();
                let old_piv_puk =
                    PivPin::new(puk).map_err(|e| RpcError::invalid_params(format!("{e}")))?;
                let new_piv_puk =
                    PivPin::new(new_puk).map_err(|e| RpcError::invalid_params(format!("{e}")))?;
                session
                    .change_puk(&old_piv_puk, &new_piv_puk)
                    .map_err(handle_pin_error)?;
                drop(session_guard);
                let info = self.refreshed_info();
                Ok(RpcResponse::with_flags(
                    json!({ "info": info }),
                    vec!["device_info"],
                ))
            }
            "unblock_pin" => {
                let puk = params
                    .get("puk")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| RpcError::invalid_params("Missing puk"))?;
                let new_pin = params
                    .get("new_pin")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| RpcError::invalid_params("Missing new_pin"))?;
                let mut session_guard = self.session.lock().unwrap();
                let session = session_guard.as_mut().unwrap();
                let piv_puk =
                    PivPin::new(puk).map_err(|e| RpcError::invalid_params(format!("{e}")))?;
                let piv_new_pin =
                    PivPin::new(new_pin).map_err(|e| RpcError::invalid_params(format!("{e}")))?;
                session
                    .unblock_pin(&piv_puk, &piv_new_pin)
                    .map_err(handle_pin_error)?;
                drop(session_guard);
                let info = self.refreshed_info();
                Ok(RpcResponse::with_flags(
                    json!({ "info": info }),
                    vec!["device_info"],
                ))
            }
            "reset" => {
                let mut session_guard = self.session.lock().unwrap();
                let session = session_guard.as_mut().unwrap();
                session
                    .reset()
                    .map_err(|e| RpcError::new("device-error", format!("{e}")))?;
                *self.pin_attempts.lock().unwrap() = PinAttempts {
                    remaining: 3,
                    total: 3,
                };
                self.authenticated = false;
                drop(session_guard);
                let info = self.refreshed_info();
                Ok(RpcResponse::with_flags(
                    json!({ "info": info }),
                    vec!["device_info"],
                ))
            }
            "validate_rfc4514" => {
                let data = params
                    .get("data")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| RpcError::invalid_params("Missing data"))?;
                let status = Name::from_str(data).is_ok();
                Ok(RpcResponse::new(json!({ "status": status })))
            }
            _ => Err(RpcError::no_such_action(action)),
        }
    }
}

/// Check if an RpcError wraps a SW=0x6982 (Security Condition Not Satisfied).
fn is_security_condition_error(e: &RpcError) -> bool {
    e.status == "device-error" && e.message.contains("SW=0x6982")
}

fn handle_pin_error(e: PivError) -> RpcError {
    match &e {
        PivError::InvalidPin(attempts_remaining) => RpcError::with_body(
            "invalid-pin",
            "Wrong PIN",
            json!({ "attempts_remaining": attempts_remaining }),
        ),
        _ => RpcError::new("device-error", format!("{e}")),
    }
}

/// Generate and write a new CHUID to the device.
fn generate_chuid(session: &mut PivSession<impl SmartCardConnection>) -> Result<(), RpcError> {
    let chuid = yubikit::piv_util::generate_chuid()
        .map_err(|e| RpcError::new("rng-error", format!("{e}")))?
        .to_bytes();

    session
        .put_object(ObjectId::Chuid, Some(&chuid))
        .map_err(|e| RpcError::new("device-error", format!("Failed to update CHUID: {e}")))?;
    Ok(())
}

// --- Certificate/key parsing helpers ---

fn parse_cert_info(cert_der: &[u8]) -> Option<Value> {
    let fingerprint = hex::encode(sha2::Sha256::digest(cert_der));
    let cert = Certificate::from_der(cert_der).ok()?;
    let tbs = cert.tbs_certificate();

    let subject = tbs.subject().to_string();
    let issuer = tbs.issuer().to_string();
    let serial = hex::encode(tbs.serial_number().as_bytes());
    let not_before = tbs.validity().not_before.to_string();
    let not_after = tbs.validity().not_after.to_string();

    let key_type =
        PublicKey::from_spki(&tbs.subject_public_key_info().to_der().unwrap_or_default())
            .ok()
            .and_then(|pk| KeyType::from_public_key(&pk).ok())
            .map(|kt| json!(kt as u8))
            .unwrap_or(json!(null));

    Some(json!({
        "key_type": key_type,
        "subject": subject,
        "issuer": issuer,
        "serial": serial,
        "not_valid_before": not_before,
        "not_valid_after": not_after,
        "fingerprint": fingerprint,
    }))
}

/// Decode PEM data (first block) to DER bytes.
fn pem_decode(text: &str) -> Result<Vec<u8>, RpcError> {
    let (_, der) = der::Document::from_pem(text)
        .map_err(|e| RpcError::new("parse-error", format!("Failed to decode PEM: {e}")))?;
    Ok(der.to_vec())
}

/// Check if data looks like a PKCS#12 file.
fn is_pkcs12(data: &[u8]) -> bool {
    if data.len() < 10 || data[0] != 0x30 {
        return false;
    }
    let len_byte = data[1];
    let offset = if len_byte & 0x80 == 0 {
        2
    } else {
        2 + (len_byte & 0x7f) as usize
    };
    offset + 3 <= data.len()
        && data[offset] == 0x02
        && data[offset + 1] == 0x01
        && data[offset + 2] == 0x03
}

/// Result of parsing a file for import.
struct ParsedFile {
    private_key: Option<Vec<u8>>,
    certificate: Option<Vec<u8>>,
    /// The file requires a password that was not provided (or was wrong).
    password_required: bool,
}

/// Parse file data into (optional private key DER, optional cert DER).
/// Handles PEM, DER, encrypted PEM, and PKCS#12.
fn parse_file(data: &[u8], password: Option<&str>) -> ParsedFile {
    let mut private_key = None;
    let mut certificate = None;

    // Try to parse as text (PEM)
    if let Ok(text) = std::str::from_utf8(data)
        && text.contains("-----BEGIN")
    {
        // Try certificate PEM
        if text.contains("CERTIFICATE")
            && let Ok(der) = pem_decode(text)
            && Certificate::from_der(&der).is_ok()
        {
            certificate = Some(der);
        }

        // Try private key PEM
        let mut password_required = false;
        if text.contains("ENCRYPTED") {
            if let Some(pw) = password {
                if let Ok(der) = decrypt_pem_private_key(text, pw) {
                    private_key = Some(der);
                } else {
                    password_required = true;
                }
            } else {
                password_required = true;
            }
        } else if text.contains("PRIVATE KEY")
            && let Ok(der) = pem_decode(text)
        {
            private_key = Some(der);
        }

        return ParsedFile {
            private_key,
            certificate,
            password_required,
        };
    }

    // Try PKCS#12
    if is_pkcs12(data) {
        let pw = password.unwrap_or("");
        if let Ok((key, cert)) = extract_from_pkcs12(data, pw) {
            private_key = key;
            certificate = cert;
        }
        let password_required = private_key.is_none() && certificate.is_none();
        return ParsedFile {
            private_key,
            certificate,
            password_required,
        };
    }

    // Try as DER certificate
    if Certificate::from_der(data).is_ok() {
        certificate = Some(data.to_vec());
    }

    // Try as DER private key (PKCS#8)
    if PrivateKey::from_pkcs8(data).is_ok() {
        private_key = Some(data.to_vec());
    }

    ParsedFile {
        private_key,
        certificate,
        password_required: false,
    }
}

fn decrypt_pem_private_key(pem_text: &str, password: &str) -> Result<Vec<u8>, RpcError> {
    use pkcs8::EncryptedPrivateKeyInfoRef;

    let der = pem_decode(pem_text)?;
    let enc_key = EncryptedPrivateKeyInfoRef::try_from(der.as_slice())
        .map_err(|e| RpcError::new("parse-error", format!("Failed to parse encrypted key: {e}")))?;
    let dec_key = enc_key
        .decrypt(password)
        .map_err(|_| RpcError::new("wrong-password", "Wrong password for encrypted key"))?;
    Ok(dec_key.as_bytes().to_vec())
}

fn extract_from_pkcs12(data: &[u8], password: &str) -> Result<KeyCertPair, RpcError> {
    use p12_keystore::{KeyStore, KeyStoreEntry, Pkcs12ImportPolicy};

    let ks = KeyStore::from_pkcs12(data, password, Pkcs12ImportPolicy::Strict)
        .map_err(|e| RpcError::new("parse-error", format!("Failed to parse PKCS#12: {e}")))?;

    let mut private_key = None;
    let mut certificate = None;

    // Try to get key + cert from a key chain first
    if let Some((_, chain)) = ks.private_key_chain() {
        private_key = Some(chain.key().as_der().to_vec());
        if let Some(cert) = chain.certs().first() {
            certificate = Some(cert.as_der().to_vec());
        }
    }

    // If no cert from chain, look for standalone certs
    if certificate.is_none() {
        for (_, entry) in ks.entries() {
            if let KeyStoreEntry::Certificate(cert) = entry {
                certificate = Some(cert.as_der().to_vec());
                break;
            }
        }
    }

    Ok((private_key, certificate))
}

fn random_serial_number() -> Result<SerialNumber, RpcError> {
    let mut buf = [0u8; 16];
    getrandom::fill(&mut buf).map_err(|e| RpcError::new("rng-error", format!("{e}")))?;
    buf[0] &= 0x7F;
    if buf[0] == 0 {
        buf[0] = 0x01;
    }
    SerialNumber::new(&buf).map_err(|e| RpcError::new("serial-error", format!("{e}")))
}

// Preserve the extensions emitted by the former x509-cert Profile::Root.
struct SelfSignedRoot(Name);

impl BuilderProfile for SelfSignedRoot {
    fn get_issuer(&self, subject: &Name) -> Name {
        subject.clone()
    }

    fn get_subject(&self) -> Name {
        self.0.clone()
    }

    fn build_extensions(
        &self,
        spki: x509_cert::spki::SubjectPublicKeyInfoRef<'_>,
        _: x509_cert::spki::SubjectPublicKeyInfoRef<'_>,
        tbs: &x509_cert::TbsCertificate,
    ) -> x509_cert::builder::Result<Vec<x509_cert::ext::Extension>> {
        use x509_cert::ext::ToExtension;
        use x509_cert::ext::pkix::{BasicConstraints, KeyUsage, KeyUsages, SubjectKeyIdentifier};

        let subject = tbs.subject();
        let mut extensions =
            vec![SubjectKeyIdentifier::try_from(spki)?.to_extension(subject, &[])?];
        extensions.push(
            BasicConstraints {
                ca: true,
                path_len_constraint: None,
            }
            .to_extension(subject, &extensions)?,
        );
        extensions.push(
            KeyUsage(KeyUsages::KeyCertSign | KeyUsages::CRLSign)
                .to_extension(subject, &extensions)?,
        );
        Ok(extensions)
    }
}

// --- SlotsNode ---

struct SlotsNode {
    session: SharedPivSession,
    pin_attempts: SharedPinAttempts,
}

impl SlotsNode {
    fn new(session: SharedPivSession, pin_attempts: SharedPinAttempts) -> Self {
        Self {
            session,
            pin_attempts,
        }
    }
}

impl RpcNode for SlotsNode {
    fn list_children(&mut self) -> BTreeMap<String, Value> {
        let mut children = BTreeMap::new();

        if let Some(ref mut session) = *self.session.lock().unwrap() {
            for slot in all_slots() {
                let slot_hex = format!("{:02x}", slot as u8);

                // Try to get metadata (5.3.0+)
                let metadata = session.get_slot_metadata(slot).ok();

                // Try to get certificate
                let cert_der = session.get_certificate(slot).ok();

                let metadata_json = metadata.as_ref().map(metadata_to_json);
                let cert_info = cert_der.as_ref().and_then(|der| parse_cert_info(der));
                let public_key_match = match (&cert_der, &metadata) {
                    (Some(cert), Some(meta)) => Some(public_key_match(cert, meta)),
                    _ => None,
                };

                let info = json!({
                    "slot": slot as u8,
                    "name": slot_name(slot),
                    "metadata": metadata_json,
                    "cert_info": cert_info,
                    "public_key_match": public_key_match,
                });

                children.insert(slot_hex, info);
            }
        }
        children
    }

    fn call_action(
        &mut self,
        action: &str,
        _params: &Value,
        _signal: SignalFn,
        _cancel: &AtomicBool,
    ) -> Result<RpcResponse, RpcError> {
        Err(RpcError::no_such_action(action))
    }

    fn create_child(&mut self, name: &str) -> Result<Box<dyn RpcNode>, RpcError> {
        let slot_num = u8::from_str_radix(name, 16).map_err(|_| RpcError::no_such_node(name))?;
        let slot = Slot::from_u8(slot_num).ok_or_else(|| RpcError::no_such_node(name))?;

        if self.session.lock().unwrap().is_none() {
            return Err(RpcError::new("session-error", "No active PIV session"));
        }

        Ok(Box::new(SlotNode::new(
            self.session.clone(),
            self.pin_attempts.clone(),
            slot,
        )))
    }
}

// --- SlotNode ---

struct SlotNode {
    session: SharedPivSession,
    pin_attempts: SharedPinAttempts,
    slot: Slot,
    cached_metadata: Option<yubikit::piv::SlotMetadata>,
    cached_cert_der: Option<Vec<u8>>,
}

impl SlotNode {
    fn new(session: SharedPivSession, pin_attempts: SharedPinAttempts, slot: Slot) -> Self {
        let (metadata, cert_der) = {
            let mut guard = session.lock().unwrap();
            let s = guard.as_mut().unwrap();
            (s.get_slot_metadata(slot).ok(), s.get_certificate(slot).ok())
        };
        Self {
            session,
            pin_attempts,
            slot,
            cached_metadata: metadata,
            cached_cert_der: cert_der,
        }
    }

    fn refresh_cache(&mut self) {
        if let Some(ref mut session) = *self.session.lock().unwrap() {
            self.cached_metadata = session.get_slot_metadata(self.slot).ok();
            self.cached_cert_der = session.get_certificate(self.slot).ok();
        }
    }
}

impl RpcNode for SlotNode {
    fn get_data(&self) -> Value {
        let metadata_json = self.cached_metadata.as_ref().map(metadata_to_json);
        let cert_pem = self.cached_cert_der.as_ref().and_then(|der| {
            Certificate::from_der(der)
                .ok()
                .and_then(|cert| cert.to_pem(LineEnding::LF).ok())
        });
        json!({
            "id": format!("{:02x}", self.slot as u8),
            "name": slot_name(self.slot),
            "metadata": metadata_json,
            "certificate": cert_pem,
        })
    }

    fn list_actions(&self) -> Vec<&'static str> {
        let mut actions = vec!["examine_file", "import_file", "generate"];
        if self.cached_cert_der.is_some() || self.cached_metadata.is_some() {
            actions.push("delete");
        }
        if self.cached_metadata.is_some() {
            actions.push("move_key");
        }
        actions
    }

    fn call_action(
        &mut self,
        action: &str,
        params: &Value,
        signal: SignalFn,
        _cancel: &AtomicBool,
    ) -> Result<RpcResponse, RpcError> {
        self._call_action(action, params, signal).map_err(|e| {
            if is_security_condition_error(&e) {
                RpcError::auth_required()
            } else {
                e
            }
        })
    }
}

impl SlotNode {
    fn _call_action(
        &mut self,
        action: &str,
        params: &Value,
        signal: SignalFn,
    ) -> Result<RpcResponse, RpcError> {
        match action {
            "delete" => {
                {
                    let mut session_guard = self.session.lock().unwrap();
                    let session = session_guard.as_mut().unwrap();
                    let delete_cert = params
                        .get("delete_cert")
                        .and_then(|v| v.as_bool())
                        .unwrap_or(false);
                    let delete_key = params
                        .get("delete_key")
                        .and_then(|v| v.as_bool())
                        .unwrap_or(false);

                    if !delete_cert && !delete_key {
                        return Err(RpcError::invalid_params("Missing delete option"));
                    }

                    if delete_cert {
                        session
                            .delete_certificate(self.slot)
                            .map_err(|e| RpcError::new("device-error", format!("{e}")))?;
                        generate_chuid(session)?;
                    }
                    if delete_key {
                        session
                            .delete_key(self.slot)
                            .map_err(|e| RpcError::new("device-error", format!("{e}")))?;
                    }
                }
                self.refresh_cache();

                Ok(RpcResponse::new(json!({})))
            }
            "move_key" => {
                let dest_str = params
                    .get("destination")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| RpcError::invalid_params("Missing destination"))?;
                let dest_num = u8::from_str_radix(dest_str, 16)
                    .map_err(|_| RpcError::invalid_params("Invalid destination slot"))?;
                let dest = Slot::from_u8(dest_num)
                    .ok_or_else(|| RpcError::invalid_params("Invalid destination slot"))?;
                let overwrite_key = params
                    .get("overwrite_key")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);
                let include_certificate = params
                    .get("include_certificate")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);

                {
                    let mut session_guard = self.session.lock().unwrap();
                    let session = session_guard.as_mut().unwrap();

                    // Read source cert object if we need to move it
                    let source_object = if include_certificate {
                        session.get_object(ObjectId::from_slot(self.slot)).ok()
                    } else {
                        None
                    };

                    if overwrite_key {
                        session
                            .delete_key(dest)
                            .map_err(|e| RpcError::new("device-error", format!("{e}")))?;
                    }
                    session
                        .move_key(self.slot, dest)
                        .map_err(|e| RpcError::new("device-error", format!("{e}")))?;

                    if include_certificate {
                        if let Some(obj) = source_object {
                            session
                                .put_object(ObjectId::from_slot(dest), Some(&obj))
                                .map_err(|e| RpcError::new("device-error", format!("{e}")))?;
                        }
                        session
                            .delete_certificate(self.slot)
                            .map_err(|e| RpcError::new("device-error", format!("{e}")))?;
                        generate_chuid(session)?;
                    }
                }
                self.refresh_cache();

                Ok(RpcResponse::new(json!({})))
            }
            "examine_file" => {
                let data_hex = params
                    .get("data")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| RpcError::invalid_params("Missing data"))?;
                let data = hex::decode(data_hex)
                    .map_err(|_| RpcError::invalid_params("Invalid hex data"))?;
                let password = params.get("password").and_then(|v| v.as_str());

                let parsed = parse_file(&data, password);

                if parsed.password_required
                    && parsed.private_key.is_none()
                    && parsed.certificate.is_none()
                {
                    return Ok(RpcResponse::new(json!({"status": false})));
                }

                // Determine key type from private key
                let key_type = parsed.private_key.as_ref().and_then(|der| {
                    PrivateKey::from_pkcs8(der)
                        .ok()
                        .and_then(|pk| KeyType::try_from(&pk.algorithm()).ok())
                        .map(|kt| json!(kt as u8))
                });

                // Get cert info
                let cert_info = parsed
                    .certificate
                    .as_ref()
                    .and_then(|der| parse_cert_info(der));

                Ok(RpcResponse::new(json!({
                    "status": true,
                    "password": password.is_some(),
                    "key_type": key_type,
                    "cert_info": cert_info,
                })))
            }
            "import_file" => {
                let data_hex = params
                    .get("data")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| RpcError::invalid_params("Missing data"))?;
                let data = hex::decode(data_hex)
                    .map_err(|_| RpcError::invalid_params("Invalid hex data"))?;
                let password = params.get("password").and_then(|v| v.as_str());

                let parsed = parse_file(&data, password);

                if parsed.private_key.is_none() && parsed.certificate.is_none() {
                    if parsed.password_required {
                        return Err(RpcError::new("password-required", "Password is required"));
                    }
                    return Err(RpcError::invalid_params("Failed to parse"));
                }

                let private_key_der = parsed.private_key;
                let certificate_der = parsed.certificate;

                let (public_key_pem, cert_pem, import_metadata) = {
                    let mut session_guard = self.session.lock().unwrap();
                    let session = session_guard.as_mut().unwrap();

                    let mut public_key_pem: Option<String> = None;
                    if let Some(ref key_der) = private_key_der {
                        let private_key = PrivateKey::from_pkcs8(key_der).map_err(|e| {
                            RpcError::new("parse-error", format!("Failed to parse key: {e}"))
                        })?;

                        let pin_policy_val = params
                            .get("pin_policy")
                            .and_then(|v| v.as_u64())
                            .unwrap_or(PinPolicy::Default as u64);
                        let pin_policy = PinPolicy::from_u8(pin_policy_val as u8)
                            .ok_or_else(|| RpcError::invalid_params("Invalid pin_policy"))?;
                        let touch_policy_val = params
                            .get("touch_policy")
                            .and_then(|v| v.as_u64())
                            .unwrap_or(TouchPolicy::Default as u64);
                        let touch_policy = TouchPolicy::from_u8(touch_policy_val as u8)
                            .ok_or_else(|| RpcError::invalid_params("Invalid touch_policy"))?;

                        session
                            .put_key(self.slot, &private_key, pin_policy, touch_policy)
                            .map_err(|e| {
                                RpcError::new("device-error", format!("Failed to import key: {e}"))
                            })?;

                        // Try to get the public key in SPKI PEM form
                        if let Ok(metadata) = session.get_slot_metadata(self.slot)
                            && let Ok(spki_der) = metadata.public_key.to_spki()
                            && let Ok(spki) = SubjectPublicKeyInfoOwned::from_der(&spki_der)
                            && let Ok(pem) = spki.to_pem(LineEnding::LF)
                        {
                            public_key_pem = Some(pem);
                        }
                    }

                    let mut cert_pem: Option<String> = None;
                    if let Some(ref cert_der) = certificate_der {
                        session
                            .put_certificate(self.slot, cert_der, false)
                            .map_err(|e| {
                                RpcError::new(
                                    "device-error",
                                    format!("Failed to import certificate: {e}"),
                                )
                            })?;
                        generate_chuid(session)?;

                        if let Ok(cert) = Certificate::from_der(cert_der)
                            && let Ok(pem) = cert.to_pem(LineEnding::LF)
                        {
                            cert_pem = Some(pem);
                        }
                    }

                    // Get metadata for response (matching Python)
                    let import_metadata = if private_key_der.is_some() {
                        session
                            .get_slot_metadata(self.slot)
                            .ok()
                            .map(|m| metadata_to_json(&m))
                    } else {
                        None
                    };

                    (public_key_pem, cert_pem, import_metadata)
                };
                self.refresh_cache();

                Ok(RpcResponse::with_flags(
                    json!({
                        "metadata": import_metadata,
                        "public_key": public_key_pem,
                        "certificate": cert_pem,
                    }),
                    vec!["device_info"],
                ))
            }
            "generate" => {
                let key_type_val = params
                    .get("key_type")
                    .and_then(|v| v.as_u64())
                    .ok_or_else(|| RpcError::invalid_params("Missing key_type"))?;
                let key_type = KeyType::from_u8(key_type_val as u8)
                    .ok_or_else(|| RpcError::invalid_params("Invalid key_type"))?;
                let pin_policy_val = params
                    .get("pin_policy")
                    .and_then(|v| v.as_u64())
                    .unwrap_or(PinPolicy::Default as u64);
                let pin_policy = PinPolicy::from_u8(pin_policy_val as u8)
                    .ok_or_else(|| RpcError::invalid_params("Invalid pin_policy"))?;
                let touch_policy_val = params
                    .get("touch_policy")
                    .and_then(|v| v.as_u64())
                    .unwrap_or(TouchPolicy::Default as u64);
                let touch_policy = TouchPolicy::from_u8(touch_policy_val as u8)
                    .ok_or_else(|| RpcError::invalid_params("Invalid touch_policy"))?;
                let generate_type = params
                    .get("generate_type")
                    .and_then(|v| v.as_str())
                    .unwrap_or("certificate");
                if !matches!(generate_type, "publicKey" | "csr" | "certificate") {
                    return Err(RpcError::invalid_params(format!(
                        "Invalid generate_type: {generate_type}"
                    )));
                }
                if generate_type != "publicKey"
                    && matches!(
                        key_type,
                        KeyType::X25519
                            | KeyType::MlKem512
                            | KeyType::MlKem768
                            | KeyType::MlKem1024
                    )
                {
                    return Err(RpcError::invalid_params(
                        "This key type cannot sign a certificate or CSR",
                    ));
                }

                let (public_key_pem, result) = {
                    let mut session_guard = self.session.lock().unwrap();
                    let session = session_guard.as_mut().unwrap();

                    // Generate the key (returns PublicKey)
                    let public_key = session
                        .generate_key(self.slot, key_type, pin_policy, touch_policy)
                        .map_err(|e| RpcError::new("device-error", format!("{e}")))?;

                    let spki_der = public_key.to_spki().map_err(|e| {
                        RpcError::new("device-error", format!("Failed to encode SPKI: {e}"))
                    })?;

                    // Encode as PEM for the response
                    let spki = SubjectPublicKeyInfoOwned::from_der(&spki_der).map_err(|e| {
                        RpcError::new("device-error", format!("Failed to parse SPKI: {e}"))
                    })?;
                    let public_key_pem = spki.to_pem(LineEnding::LF).map_err(|e| {
                        RpcError::new("device-error", format!("Failed to encode PEM: {e}"))
                    })?;

                    // Verify PIN if needed (for signing operations)
                    if generate_type != "publicKey"
                        && pin_policy != PinPolicy::Never
                        && let Some(pin) = params.get("pin").and_then(|v| v.as_str())
                    {
                        let piv_pin = PivPin::new(pin)
                            .map_err(|e| RpcError::invalid_params(format!("{e}")))?;
                        self.pin_attempts
                            .lock()
                            .unwrap()
                            .verify_pin(session, &piv_pin)
                            .map_err(handle_pin_error)?;
                    }

                    if touch_policy == TouchPolicy::Always || touch_policy == TouchPolicy::Cached {
                        signal("touch", json!(null));
                    }

                    let result = match generate_type {
                        "publicKey" => public_key_pem.clone(),
                        "csr" => {
                            let subject = params
                                .get("subject")
                                .and_then(|v| v.as_str())
                                .ok_or_else(|| RpcError::invalid_params("Missing subject"))?;
                            let subject_name = Name::from_str(subject).map_err(|e| {
                                RpcError::invalid_params(format!("Invalid subject DN: {e}"))
                            })?;

                            let hash_alg = hash_algorithm_for_key_type(key_type);
                            let signer =
                                PivSigner::new(session, self.slot, key_type, hash_alg, &spki_der);
                            let builder = RequestBuilder::new(subject_name).map_err(|e| {
                                RpcError::new(
                                    "device-error",
                                    format!("Failed to create CSR builder: {e}"),
                                )
                            })?;

                            let csr = builder.build::<_, PivSignature>(&signer).map_err(|e| {
                                RpcError::new("device-error", format!("Failed to build CSR: {e}"))
                            })?;

                            csr.to_pem(LineEnding::LF).map_err(|e| {
                                RpcError::new(
                                    "device-error",
                                    format!("Failed to encode CSR PEM: {e}"),
                                )
                            })?
                        }
                        "certificate" => {
                            let subject = params
                                .get("subject")
                                .and_then(|v| v.as_str())
                                .ok_or_else(|| RpcError::invalid_params("Missing subject"))?;
                            let subject_name = Name::from_str(subject).map_err(|e| {
                                RpcError::invalid_params(format!("Invalid subject DN: {e}"))
                            })?;

                            // Parse validity dates (YYYY-MM-DD format)
                            let today = jiff::Timestamp::now()
                                .to_zoned_datetime(jiff::tz::TimeZone::UTC)
                                .date();
                            let default_from = today.strftime("%Y-%m-%d").to_string();
                            let default_to = today
                                .saturating_add(jiff::Span::new().days(365))
                                .strftime("%Y-%m-%d")
                                .to_string();
                            let valid_from_str = params
                                .get("valid_from")
                                .and_then(|v| v.as_str())
                                .unwrap_or(&default_from);
                            let valid_to_str = params
                                .get("valid_to")
                                .and_then(|v| v.as_str())
                                .unwrap_or(&default_to);

                            let not_before = jiff::civil::Date::strptime(
                                "%Y-%m-%d",
                                valid_from_str,
                            )
                            .map_err(|e| {
                                RpcError::invalid_params(format!("Invalid valid_from date: {e}"))
                            })?;
                            let not_after = jiff::civil::Date::strptime("%Y-%m-%d", valid_to_str)
                                .map_err(|e| {
                                RpcError::invalid_params(format!("Invalid valid_to date: {e}"))
                            })?;

                            let duration_secs =
                                not_before.duration_until(not_after).as_secs().max(0) as u64;

                            let serial = random_serial_number()?;
                            let validity = Validity::from_now(Duration::from_secs(duration_secs))
                                .map_err(|e| {
                                RpcError::new("device-error", format!("Invalid validity: {e}"))
                            })?;

                            let hash_alg = hash_algorithm_for_key_type(key_type);

                            let cert_der = {
                                let signer = PivSigner::new(
                                    session, self.slot, key_type, hash_alg, &spki_der,
                                );
                                let builder = CertificateBuilder::new(
                                    SelfSignedRoot(subject_name),
                                    serial,
                                    validity,
                                    spki,
                                )
                                .map_err(|e| {
                                    RpcError::new(
                                        "device-error",
                                        format!("Failed to create cert builder: {e}"),
                                    )
                                })?;

                                let cert =
                                    builder.build::<_, PivSignature>(&signer).map_err(|e| {
                                        RpcError::new(
                                            "device-error",
                                            format!("Failed to build certificate: {e}"),
                                        )
                                    })?;

                                cert.to_der().map_err(|e| {
                                    RpcError::new(
                                        "device-error",
                                        format!("Failed to encode certificate: {e}"),
                                    )
                                })?
                            };

                            // Store the certificate on the device
                            session
                                .put_certificate(self.slot, &cert_der, false)
                                .map_err(|e| {
                                    RpcError::new(
                                        "device-error",
                                        format!("Failed to store certificate: {e}"),
                                    )
                                })?;
                            generate_chuid(session)?;

                            let cert = Certificate::from_der(&cert_der).map_err(|e| {
                                RpcError::new(
                                    "device-error",
                                    format!("Failed to parse certificate: {e}"),
                                )
                            })?;
                            cert.to_pem(LineEnding::LF).map_err(|e| {
                                RpcError::new("device-error", format!("Failed to encode PEM: {e}"))
                            })?
                        }
                        other => {
                            return Err(RpcError::invalid_params(format!(
                                "Invalid generate_type: {other}"
                            )));
                        }
                    };

                    (public_key_pem, result)
                };

                self.refresh_cache();
                Ok(RpcResponse::with_flags(
                    json!({
                        "public_key": public_key_pem,
                        "result": result,
                    }),
                    vec!["device_info"],
                ))
            }
            _ => Err(RpcError::no_such_action(action)),
        }
    }
}

/// Choose an appropriate hash algorithm for the given key type.
fn hash_algorithm_for_key_type(key_type: KeyType) -> HashAlgorithm {
    match key_type {
        KeyType::EccP384 => HashAlgorithm::Sha384,
        _ => HashAlgorithm::Sha256,
    }
}

/// All PIV slots except Attestation (matching Python's `set(SLOT) - {SLOT.ATTESTATION}`).
fn all_slots() -> Vec<Slot> {
    vec![
        Slot::Authentication,
        Slot::Signature,
        Slot::KeyManagement,
        Slot::CardAuth,
        Slot::Retired1,
        Slot::Retired2,
        Slot::Retired3,
        Slot::Retired4,
        Slot::Retired5,
        Slot::Retired6,
        Slot::Retired7,
        Slot::Retired8,
        Slot::Retired9,
        Slot::Retired10,
        Slot::Retired11,
        Slot::Retired12,
        Slot::Retired13,
        Slot::Retired14,
        Slot::Retired15,
        Slot::Retired16,
        Slot::Retired17,
        Slot::Retired18,
        Slot::Retired19,
        Slot::Retired20,
    ]
}

/// Get the Python-compatible slot name (UPPERCASE, matching Python IntEnum `.name`).
fn slot_name(slot: Slot) -> &'static str {
    match slot {
        Slot::Authentication => "AUTHENTICATION",
        Slot::Signature => "SIGNATURE",
        Slot::KeyManagement => "KEY_MANAGEMENT",
        Slot::CardAuth => "CARD_AUTH",
        Slot::Retired1 => "RETIRED1",
        Slot::Retired2 => "RETIRED2",
        Slot::Retired3 => "RETIRED3",
        Slot::Retired4 => "RETIRED4",
        Slot::Retired5 => "RETIRED5",
        Slot::Retired6 => "RETIRED6",
        Slot::Retired7 => "RETIRED7",
        Slot::Retired8 => "RETIRED8",
        Slot::Retired9 => "RETIRED9",
        Slot::Retired10 => "RETIRED10",
        Slot::Retired11 => "RETIRED11",
        Slot::Retired12 => "RETIRED12",
        Slot::Retired13 => "RETIRED13",
        Slot::Retired14 => "RETIRED14",
        Slot::Retired15 => "RETIRED15",
        Slot::Retired16 => "RETIRED16",
        Slot::Retired17 => "RETIRED17",
        Slot::Retired18 => "RETIRED18",
        Slot::Retired19 => "RETIRED19",
        Slot::Retired20 => "RETIRED20",
        Slot::Attestation => "ATTESTATION",
        _ => "UNKNOWN",
    }
}

/// Convert SlotMetadata to JSON with integer enum values and public_key PEM.
fn metadata_to_json(metadata: &yubikit::piv::SlotMetadata) -> Value {
    let public_key_pem = metadata
        .public_key
        .to_spki()
        .ok()
        .and_then(|der| SubjectPublicKeyInfoOwned::from_der(&der).ok())
        .and_then(|spki| spki.to_pem(LineEnding::LF).ok());

    json!({
        "key_type": metadata.key_type as u8,
        "pin_policy": metadata.pin_policy as u8,
        "touch_policy": metadata.touch_policy as u8,
        "generated": metadata.generated,
        "public_key": public_key_pem,
    })
}

/// Check if a certificate's public key matches the slot metadata's public key.
fn public_key_match(cert_der: &[u8], metadata: &yubikit::piv::SlotMetadata) -> bool {
    let slot_spki = match metadata.public_key.to_spki() {
        Ok(der) => der,
        Err(_) => return false,
    };

    // Get SPKI DER from certificate
    let cert = match Certificate::from_der(cert_der) {
        Ok(c) => c,
        Err(_) => return false,
    };
    let cert_spki = match cert.tbs_certificate().subject_public_key_info().to_der() {
        Ok(der) => der,
        Err(_) => return false,
    };

    slot_spki == cert_spki
}

#[cfg(test)]
mod tests {
    use super::*;
    use yubikit::__internal::tlv::tlv_encode;
    use yubikit::core::{Connection, Transport};
    use yubikit::smartcard::SmartCardError;

    fn import_fixture(name: &str) -> Vec<u8> {
        let directory = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../yubikey-manager/crates/ykman-cli/tests/fixtures");
        std::fs::read(directory.join(name)).unwrap()
    }

    #[test]
    fn imports_pkcs12_keys_and_certificates() {
        for (file, prefix, password) in [
            ("ec_p256.p12", "ec_p256", None),
            ("ec_p384.p12", "ec_p384", None),
            ("rsa_2048.p12", "rsa_2048", None),
            ("ec_p256_enc.p12", "ec_p256", Some("test123")),
            ("rsa_2048_enc.p12", "rsa_2048", Some("test123")),
            ("ec_p256_modern.p12", "ec_p256", Some("test123")),
        ] {
            let parsed = parse_file(&import_fixture(file), password);
            assert!(!parsed.password_required, "{file}");
            let private_key = parsed.private_key.expect(file);
            assert!(PrivateKey::from_pkcs8(&private_key).is_ok(), "{file}");
            assert_eq!(private_key, import_fixture(&format!("{prefix}_key.der")));
            assert_eq!(
                parsed.certificate,
                Some(import_fixture(&format!("{prefix}_cert.der"))),
                "{file}",
            );
        }
    }

    #[test]
    fn encrypted_pkcs12_requests_a_password_when_missing_or_wrong() {
        for file in ["ec_p256_enc.p12", "rsa_2048_enc.p12", "ec_p256_modern.p12"] {
            for password in [None, Some("wrong password")] {
                let parsed = parse_file(&import_fixture(file), password);
                assert!(parsed.password_required, "{file}");
                assert!(parsed.private_key.is_none(), "{file}");
                assert!(parsed.certificate.is_none(), "{file}");
            }
        }
    }

    #[test]
    fn imports_encrypted_pkcs8_pem_and_preserves_password_errors() {
        for prefix in ["ec_p256", "rsa_2048"] {
            let encrypted = import_fixture(&format!("{prefix}_key_enc.pem"));
            let parsed = parse_file(&encrypted, Some("test123"));
            assert!(!parsed.password_required);
            assert_eq!(
                parsed.private_key,
                Some(import_fixture(&format!("{prefix}_key.der"))),
            );
            assert!(parsed.certificate.is_none());

            for password in [None, Some("wrong password")] {
                let parsed = parse_file(&encrypted, password);
                assert!(parsed.password_required);
                assert!(parsed.private_key.is_none());
            }
            assert_eq!(
                decrypt_pem_private_key(std::str::from_utf8(&encrypted).unwrap(), "wrong password")
                    .unwrap_err()
                    .status,
                "wrong-password",
            );
        }
    }

    #[test]
    fn imports_unencrypted_pem_and_der() {
        for prefix in ["ec_p256", "ec_p384", "rsa_2048"] {
            for extension in ["pem", "der"] {
                let parsed =
                    parse_file(&import_fixture(&format!("{prefix}_key.{extension}")), None);
                assert!(!parsed.password_required);
                assert_eq!(
                    parsed.private_key,
                    Some(import_fixture(&format!("{prefix}_key.der"))),
                );
                assert!(parsed.certificate.is_none());

                let parsed =
                    parse_file(&import_fixture(&format!("{prefix}_cert.{extension}")), None);
                assert!(!parsed.password_required);
                assert!(parsed.private_key.is_none());
                assert_eq!(
                    parsed.certificate,
                    Some(import_fixture(&format!("{prefix}_cert.der"))),
                );
            }
        }
    }

    struct PinState {
        attempts: u32,
        total_attempts: u32,
        puk_attempts: u32,
        verified: bool,
        read_error: bool,
        supports_metadata: bool,
        objects: BTreeMap<u32, (Vec<u8>, u16)>,
        sent: Vec<Vec<u8>>,
    }

    struct MockPivConnection(Arc<Mutex<PinState>>);

    impl Connection for MockPivConnection {
        type Error = SmartCardError;
        fn close(&mut self) {}
    }

    impl SmartCardConnection for MockPivConnection {
        fn send_and_receive(&mut self, apdu: &[u8]) -> Result<(Vec<u8>, u16), SmartCardError> {
            let mut state = self.0.lock().unwrap();
            state.sent.push(apdu.to_vec());
            let response = match apdu[1] {
                0xa4 => (vec![], 0x9000),
                0xfd if state.supports_metadata => (vec![5, 3, 0], 0x9000),
                0xfd => (vec![5, 2, 6], 0x9000),
                0xf7 if state.supports_metadata && apdu[3] == 0x80 => (
                    vec![0x06, 0x02, state.total_attempts as u8, state.attempts as u8],
                    0x9000,
                ),
                0xf7 if state.supports_metadata && apdu[3] == 0x9b => {
                    (vec![0x01, 0x01, 0x03, 0x02, 0x02, 0x00, 0x01], 0x9000)
                }
                0xf7 => (vec![], 0x6d00),
                0xcb => state
                    .objects
                    .iter()
                    .find(|(id, _)| apdu.windows(3).any(|bytes| bytes == &id.to_be_bytes()[1..]))
                    .map(|(_, response)| response.clone())
                    .unwrap_or((vec![], 0x6a82)),
                0x20 if state.read_error => {
                    return Err(SmartCardError::Transport(Box::new(std::io::Error::other(
                        "test read failure",
                    ))));
                }
                0x20 if state.attempts == 0 => (vec![], 0x6983),
                0x20 if apdu.len() >= 13 => {
                    if apdu.windows(6).any(|data| data == b"123456") {
                        state.verified = true;
                        state.attempts = state.total_attempts;
                        (vec![], 0x9000)
                    } else {
                        state.verified = false;
                        state.attempts -= 1;
                        (vec![], 0x63c0 | state.attempts as u16)
                    }
                }
                0x20 if state.verified => (vec![], 0x9000),
                0x20 => (vec![], 0x63c0 | state.attempts as u16),
                0x24 => {
                    state.attempts = state.total_attempts;
                    state.verified = false;
                    (vec![], 0x9000)
                }
                0x2c if apdu.windows(8).any(|data| data == b"12345678") => {
                    state.attempts = state.total_attempts;
                    state.verified = false;
                    (vec![], 0x9000)
                }
                0x2c => {
                    state.puk_attempts = state.puk_attempts.saturating_sub(1);
                    (vec![], 0x63c0 | state.puk_attempts as u16)
                }
                0xfb => {
                    state.attempts = 3;
                    state.total_attempts = 3;
                    state.puk_attempts = 3;
                    state.verified = false;
                    (vec![], 0x9000)
                }
                0x47 => {
                    let point = hex::decode(concat!(
                        "04",
                        "6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296",
                        "4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5",
                    ))
                    .unwrap();
                    let mut public_key = vec![0x7f, 0x49, 0x43, 0x86, 0x41];
                    public_key.extend(point);
                    (public_key, 0x9000)
                }
                0x87 => (
                    vec![
                        0x7c, 0x0a, 0x82, 0x08, 0x30, 0x06, 0x02, 0x01, 0x01, 0x02, 0x01, 0x01,
                    ],
                    0x9000,
                ),
                0xdb => (vec![], 0x9000),
                instruction => panic!("Unexpected instruction: {instruction:02x}"),
            };
            Ok(response)
        }

        fn transport(&self) -> Transport {
            Transport::Usb
        }
    }

    fn node(attempts: u32) -> (PivNode, Arc<Mutex<PinState>>) {
        node_with_metadata(attempts, attempts.max(3), false)
    }

    fn node_with_metadata(
        attempts: u32,
        total_attempts: u32,
        supports_metadata: bool,
    ) -> (PivNode, Arc<Mutex<PinState>>) {
        let state = Arc::new(Mutex::new(PinState {
            attempts,
            total_attempts,
            puk_attempts: 3,
            verified: false,
            read_error: false,
            supports_metadata,
            objects: BTreeMap::new(),
            sent: Vec::new(),
        }));
        let connection: Box<dyn SmartCardConnection + Send> =
            Box::new(MockPivConnection(state.clone()));
        let node = PivNode::new(connection, Arc::new(Mutex::new(None)), None).unwrap();
        (node, state)
    }

    fn pivman_object(tag: u32, entries: &[(u32, Vec<u8>)]) -> (Vec<u8>, u16) {
        let inner: Vec<u8> = entries
            .iter()
            .flat_map(|(tag, value)| tlv_encode(*tag, value))
            .collect();
        (tlv_encode(0x53, &tlv_encode(tag, &inner)), 0x9000)
    }

    fn pivman_read_errors() -> Vec<(Vec<u8>, u16)> {
        vec![
            (vec![], 0x6982),
            (vec![], 0x6a80),
            (vec![0x53, 0x01, 0xff], 0x9000),
        ]
    }

    #[test]
    fn pivman_state_reads_report_errors_and_refresh_stored_key_flags() {
        let (node, state) = node(3);
        let mut host = crate::rpc::NodeHost::new(Box::new(node));
        let cancel = AtomicBool::new(false);
        for response in pivman_read_errors() {
            state.lock().unwrap().objects.insert(0x5fff00, response);
            let error = host
                .call("get", &[], &json!({}), &|_, _| {}, &cancel)
                .err()
                .expect("Pivman read errors must not return unprotected state");
            assert_eq!(error.status, "device-error");

            state.lock().unwrap().objects.insert(
                0x5fff00,
                pivman_object(0x80, &[(0x81, vec![2]), (0x82, vec![1; 16])]),
            );
            let response = host
                .call("get", &[], &json!({}), &|_, _| {}, &cancel)
                .unwrap();
            let data = response.body["data"].as_object().unwrap();
            assert_eq!(data.len(), 8);
            for field in [
                "version",
                "authenticated",
                "stored_key",
                "pin_attempts",
                "supports_bio",
                "chuid",
                "ccc",
                "metadata",
            ] {
                assert!(data.contains_key(field), "Missing {field}");
            }
            assert_eq!(response.body["data"]["stored_key"], true);

            state.lock().unwrap().objects.clear();
            let response = host
                .call("get", &[], &json!({}), &|_, _| {}, &cancel)
                .unwrap();
            assert_eq!(response.body["data"]["stored_key"], false);
        }
    }

    #[test]
    fn unknown_metadata_does_not_protect_the_management_key() {
        let (mut node, state) = node(3);
        state
            .lock()
            .unwrap()
            .objects
            .insert(0x5fff00, pivman_object(0x80, &[(0x82, vec![1; 16])]));
        node.prepare_get().unwrap();
        let data = node.get_data();
        assert_eq!(data["stored_key"], false);

        state.lock().unwrap().sent.clear();
        let response = node
            ._call_action("verify_pin", &json!({"pin": "123456"}))
            .unwrap();
        assert_eq!(response.body["status"], true);
        assert_eq!(response.body["authenticated"], false);
        assert_eq!(
            state
                .lock()
                .unwrap()
                .sent
                .iter()
                .map(|apdu| apdu[1])
                .collect::<Vec<_>>(),
            [0x20, 0xcb],
        );
    }

    #[test]
    fn initial_pivman_read_failure_returns_the_connection() {
        for response in pivman_read_errors() {
            let (mut node, state) = node(3);
            node.close();
            state.lock().unwrap().objects.insert(0x5fff00, response);
            let connection = node.conn.lock().unwrap().take().unwrap();
            let error = PivNode::new(connection, node.conn.clone(), None)
                .err()
                .expect("Initial pivman read must fail");
            assert_eq!(error.status, "device-error");
            assert!(node.conn.lock().unwrap().is_some());
        }
    }

    #[test]
    fn pin_verification_reports_public_and_protected_pivman_read_errors() {
        for protected in [false, true] {
            for response in pivman_read_errors() {
                let expected_status = if response.1 == 0x6982 {
                    "auth-required"
                } else {
                    "device-error"
                };
                let (mut node, state) = node(1);
                {
                    let mut state = state.lock().unwrap();
                    if protected {
                        state
                            .objects
                            .insert(0x5fff00, pivman_object(0x80, &[(0x81, vec![2])]));
                        state.objects.insert(ObjectId::Printed as u32, response);
                    } else {
                        state.objects.insert(0x5fff00, response);
                    }
                    state.sent.clear();
                }
                let error = node
                    .call_action(
                        "verify_pin",
                        &json!({"pin": "123456"}),
                        &|_, _| {},
                        &AtomicBool::new(false),
                    )
                    .err()
                    .expect("Pivman read errors must be reported after PIN verification");
                assert_eq!(error.status, expected_status);
                assert!(!node.authenticated);
                assert_eq!(node.pin_attempts.lock().unwrap().remaining, 3);
                let state = state.lock().unwrap();
                assert!(state.verified);
                assert!(!state.sent.iter().any(|apdu| apdu[1] == 0x87));
                assert_eq!(state.sent.iter().filter(|apdu| apdu[1] == 0x20).count(), 1);
            }
        }
    }

    #[test]
    fn stored_key_auto_authentication_uses_last_key_and_reverifies_pin() {
        let (mut node, state) = node(1);
        {
            let mut state = state.lock().unwrap();
            state
                .objects
                .insert(0x5fff00, pivman_object(0x80, &[(0x81, vec![2])]));
            state.objects.insert(
                ObjectId::Printed as u32,
                pivman_object(
                    0x88,
                    &[(TAG_PIVMAN_KEY, vec![0]), (TAG_PIVMAN_KEY, vec![1; 24])],
                ),
            );
            state.sent.clear();
        }
        let response = node
            ._call_action("verify_pin", &json!({"pin": "123456"}))
            .unwrap();
        assert_eq!(response.body["status"], true);
        // The mock does not complete management-key authentication.
        assert_eq!(response.body["authenticated"], false);
        assert_eq!(
            state
                .lock()
                .unwrap()
                .sent
                .iter()
                .map(|apdu| apdu[1])
                .collect::<Vec<_>>(),
            [0x20, 0xcb, 0xcb, 0x87, 0x20],
        );
        assert_eq!(node.pin_attempts.lock().unwrap().remaining, 3);
    }

    #[test]
    fn management_key_changes_stop_before_writing_if_pivman_cannot_be_read() {
        for response in pivman_read_errors() {
            let (mut node, state) = node(3);
            state.lock().unwrap().objects.insert(0x5fff00, response);
            let error = node
                ._call_action(
                    "set_key",
                    &json!({"key": hex::encode([1; 24]), "store_key": false}),
                )
                .err()
                .expect("Unreadable pivman data must prevent changing the key");
            assert_eq!(error.status, "device-error");
            assert!(
                !state
                    .lock()
                    .unwrap()
                    .sent
                    .iter()
                    .any(|apdu| matches!(apdu[1], 0xff | 0xdb))
            );
        }
    }

    #[test]
    fn verified_pin_restores_total_attempts_on_older_firmware() {
        for attempts in [1, 3, 5] {
            let (mut node, _) = node(attempts);
            assert_eq!(node.get_data()["pin_attempts"], attempts);
            node._call_action("verify_pin", &json!({"pin": "123456"}))
                .unwrap();
            assert_eq!(node.get_data()["pin_attempts"], attempts.max(3));
            assert!(node.get_data()["metadata"].is_null());
        }
    }

    #[test]
    fn verified_pin_uses_configured_total_from_metadata() {
        for total in [2, 5] {
            let (mut node, _) = node_with_metadata(1, total, true);
            assert_eq!(node.get_data()["pin_attempts"], 1);
            node._call_action("verify_pin", &json!({"pin": "123456"}))
                .unwrap();
            assert_eq!(node.pin_attempts.lock().unwrap().remaining, total);
            assert_eq!(node.get_data()["pin_attempts"], total);
        }
    }

    #[test]
    fn slot_node_pin_verification_preserves_parent_retry_count() {
        let (node, _) = node(3);
        let shared_session = node.session.clone();
        {
            let mut session = shared_session.lock().unwrap();
            let session = session.as_mut().unwrap();
            session.verify_pin(&PivPin::new("123456").unwrap()).unwrap();
            assert!(matches!(
                session.get_pin_attempts(),
                Err(PivError::NotSupported(_))
            ));
        }
        assert_eq!(node.get_data()["pin_attempts"], 3);
    }

    #[test]
    fn reset_restores_default_total_after_custom_retry_count() {
        let (mut node, _) = node(5);
        node._call_action("reset", &json!({})).unwrap();
        node._call_action("verify_pin", &json!({"pin": "123456"}))
            .unwrap();
        assert_eq!(node.get_data()["pin_attempts"], 3);
    }

    #[test]
    fn certificate_changes_write_a_non_federal_fasc_n() {
        let (node, state) = node(3);
        let mut slot = SlotNode::new(
            node.session.clone(),
            node.pin_attempts.clone(),
            Slot::Authentication,
        );
        slot.call_action(
            "delete",
            &json!({"delete_cert": true}),
            &|_, _| {},
            &AtomicBool::new(false),
        )
        .unwrap();

        let state = state.lock().unwrap();
        let apdu = state
            .sent
            .iter()
            .find(|apdu| {
                apdu[1] == 0xdb
                    && apdu
                        .windows(5)
                        .any(|id| id == [0x5c, 0x03, 0x5f, 0xc1, 0x02])
            })
            .expect("CHUID must be written");
        let start = apdu
            .windows(2)
            .position(|tag| tag == [0x30, 0x19])
            .expect("CHUID must contain a FASC-N");
        assert_eq!(
            hex::encode(&apdu[start + 2..start + 27]),
            "d4e739da739ced39ce739d836858210842108421c84210c3eb"
        );
    }

    #[test]
    fn generation_with_wrong_then_correct_pin_restores_parent_retry_count() {
        for generate_type in ["certificate", "csr"] {
            for total_attempts in [3, 5] {
                let (node, state) = node(total_attempts);
                let mut slot = SlotNode::new(
                    node.session.clone(),
                    node.pin_attempts.clone(),
                    Slot::Authentication,
                );
                let mut params = json!({
                    "key_type": KeyType::EccP256 as u8,
                    "generate_type": generate_type,
                    "subject": "CN=Test",
                    "pin": "654321",
                });
                let cancel = AtomicBool::new(false);
                let error = slot
                    .call_action("generate", &params, &|_, _| {}, &cancel)
                    .err()
                    .expect("Incorrect PIN must fail generation");
                assert_eq!(error.status, "invalid-pin");
                assert_eq!(node.get_data()["pin_attempts"], total_attempts - 1);
                params["pin"] = json!("123456");
                slot.call_action("generate", &params, &|_, _| {}, &cancel)
                    .unwrap();
                assert_eq!(state.lock().unwrap().attempts, total_attempts);
                assert_eq!(node.get_data()["pin_attempts"], total_attempts);
            }
        }
    }

    #[test]
    fn wrong_then_correct_pin_updates_cache_without_intermediate_read() {
        let (mut node, _) = node(3);
        assert!(
            node._call_action("verify_pin", &json!({"pin": "654321"}))
                .is_err()
        );
        assert_eq!(node.pin_attempts.lock().unwrap().remaining, 2);
        node._call_action("verify_pin", &json!({"pin": "123456"}))
            .unwrap();
        assert_eq!(node.get_data()["pin_attempts"], 3);
    }

    #[test]
    fn invalid_pin_and_unblock_refresh_retry_count() {
        let (mut node, _) = node(3);
        for attempts in [2, 1, 0] {
            let error = node
                ._call_action("verify_pin", &json!({"pin": "654321"}))
                .err()
                .expect("Incorrect PIN must fail");
            assert_eq!(error.status, "invalid-pin");
            assert_eq!(error.body["attempts_remaining"], attempts);
            assert_eq!(node.get_data()["pin_attempts"], attempts);
        }
        node._call_action(
            "unblock_pin",
            &json!({"puk": "12345678", "new_pin": "123456"}),
        )
        .unwrap();
        assert_eq!(node.get_data()["pin_attempts"], 3);
        node._call_action("verify_pin", &json!({"pin": "123456"}))
            .unwrap();
        assert_eq!(node.get_data()["pin_attempts"], 3);
    }

    #[test]
    fn pin_change_and_reset_refresh_retry_count() {
        let (mut node, state) = node(1);
        node._call_action("change_pin", &json!({"pin": "123456", "new_pin": "123456"}))
            .unwrap();
        assert_eq!(node.get_data()["pin_attempts"], 3);
        state.lock().unwrap().attempts = 0;
        assert_eq!(node.get_data()["pin_attempts"], 0);
        node._call_action("reset", &json!({})).unwrap();
        assert_eq!(node.get_data()["pin_attempts"], 3);
    }

    #[test]
    fn pin_attempt_cache_tracks_actual_retry_counts_including_blocked_pin() {
        let (node, state) = node(3);
        for attempts in [2, 1, 0, 3] {
            state.lock().unwrap().attempts = attempts;
            assert_eq!(node.get_data()["pin_attempts"], attempts);
        }
    }

    #[test]
    fn pin_retry_read_failure_does_not_report_a_blocked_pin() {
        let (node, state) = node(3);
        state.lock().unwrap().read_error = true;
        assert_eq!(node.get_data()["pin_attempts"], 3);
    }

    #[test]
    fn initial_pin_retry_read_failure_is_reported_and_returns_the_connection() {
        let state = Arc::new(Mutex::new(PinState {
            attempts: 3,
            total_attempts: 3,
            puk_attempts: 3,
            verified: false,
            read_error: true,
            supports_metadata: false,
            objects: BTreeMap::new(),
            sent: Vec::new(),
        }));
        let connection: Box<dyn SmartCardConnection + Send> = Box::new(MockPivConnection(state));
        let returned_connection = Arc::new(Mutex::new(None));
        let result = PivNode::new(connection, returned_connection.clone(), None);
        let error = result.err().expect("Initial PIN retry read must fail");
        assert_eq!(error.status, "device-error");
        assert!(error.message.contains("test read failure"));
        assert!(returned_connection.lock().unwrap().is_some());
    }
}

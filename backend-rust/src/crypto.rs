use crate::error::{ApiError, Result};
use aes_gcm::{
    Aes256Gcm, KeyInit, Nonce,
    aead::{Aead, Payload},
};
use base64::{
    Engine,
    engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD},
};
use hmac::{Hmac, Mac};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::HashMap;

pub fn hash(value: &str) -> String {
    hex(&Sha256::digest(value.as_bytes()))
}
fn hex(bytes: &[u8]) -> String {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    let mut s = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        s.push(DIGITS[(b >> 4) as usize] as char);
        s.push(DIGITS[(b & 15) as usize] as char);
    }
    s
}
pub fn fingerprint(key: &[u8], bytes: &[u8]) -> String {
    let mut h = <Hmac<Sha256> as Mac>::new_from_slice(key).expect("HMAC accepts every key length");
    h.update(bytes);
    hex(&h.finalize().into_bytes())
}
pub fn equal(a: &[u8], b: &[u8]) -> bool {
    use subtle::ConstantTimeEq;
    a.ct_eq(b).into()
}

#[derive(Serialize, Deserialize, Debug, Clone)]
pub struct Cursor {
    #[serde(rename = "s")]
    pub scope: String,
    #[serde(rename = "u")]
    pub user: String,
    #[serde(rename = "a")]
    pub at: i64,
    #[serde(rename = "i")]
    pub id: String,
}
pub fn encode_cursor(key: &[u8], c: &Cursor) -> String {
    let b = serde_json::to_vec(c).unwrap();
    format!("{}.{}", URL_SAFE_NO_PAD.encode(&b), fingerprint(key, &b))
}
pub fn decode_cursor(key: &[u8], text: &str, user: &str, scope: &str) -> Result<Cursor> {
    if text.len() > 1600 {
        return Err(ApiError::invalid());
    }
    let (body, tag) = text.split_once('.').ok_or_else(ApiError::invalid)?;

    let b = URL_SAFE_NO_PAD
        .decode(body)
        .map_err(|_| ApiError::invalid())?;

    if b.len() > 1024 || !equal(fingerprint(key, &b).as_bytes(), tag.as_bytes()) {
        return Err(ApiError::invalid());
    }
    let c: Cursor = serde_json::from_slice(&b).map_err(|_| ApiError::invalid())?;

    if c.user != user || c.scope != scope {
        return Err(ApiError::invalid());
    }
    Ok(c)
}
pub fn aad(user: &str, account: &str, provider: &str, kind: &str) -> Vec<u8> {
    serde_json::to_vec(&["libseat:v1", user, account, provider, kind]).unwrap()
}

pub struct Cipher {
    keys: HashMap<String, Aes256Gcm>,
}
impl Cipher {
    pub fn seal(
        &self,
        key_id: &str,
        plain: &[u8],
        associated: &[u8],
    ) -> Result<(Vec<u8>, Vec<u8>)> {
        use rand::RngCore;
        let mut nonce = vec![0; 12];
        rand::rngs::OsRng.fill_bytes(&mut nonce);
        let a = self.keys.get(key_id).ok_or_else(ApiError::internal)?;

        let encrypted = a
            .encrypt(
                Nonce::from_slice(&nonce),
                Payload {
                    msg: plain,
                    aad: associated,
                },
            )
            .map_err(|_| ApiError::internal())?;

        Ok((nonce, encrypted))
    }
    pub fn new(keys: HashMap<String, Vec<u8>>) -> Result<Self> {
        let keys = keys
            .into_iter()
            .map(|(id, k)| {
                Aes256Gcm::new_from_slice(&k)
                    .map(|a| (id, a))
                    .map_err(|_| ApiError::internal())
            })
            .collect::<Result<_>>()?;

        Ok(Self { keys })
    }
    pub fn open(
        &self,
        key_id: &str,
        nonce: &[u8],
        ciphertext: &[u8],
        associated: &[u8],
    ) -> Result<Vec<u8>> {
        let err = || ApiError::new(503, "KEY_UNAVAILABLE", "无法解密存储凭据，请检查密钥配置");
        let cipher = self.keys.get(key_id).ok_or_else(err)?;

        if nonce.len() != 12 {
            return Err(err());
        }
        cipher
            .decrypt(
                Nonce::from_slice(nonce),
                Payload {
                    msg: ciphertext,
                    aad: associated,
                },
            )
            .map_err(|_| err())
    }
}
pub fn token() -> String {
    use rand::RngCore;
    let mut b = [0; 32];
    rand::rngs::OsRng.fill_bytes(&mut b);
    URL_SAFE_NO_PAD.encode(b)
}
pub fn go_json<T: Serialize>(v: &T) -> Vec<u8> {
    serde_json::to_string(v)
        .unwrap()
        .replace('&', "\\u0026")
        .replace('<', "\\u003c")
        .replace('>', "\\u003e")
        .replace('\u{2028}', "\\u2028")
        .replace('\u{2029}', "\\u2029")
        .into_bytes()
}
pub fn decode_key(s: &str) -> std::result::Result<Vec<u8>, String> {
    let k = STANDARD
        .decode(s)
        .map_err(|_| "invalid base64 key".to_string())?;

    if k.len() != 32 {
        return Err("key must have 32 bytes".into());
    }
    Ok(k)
}

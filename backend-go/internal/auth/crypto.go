package auth

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"

	"libseat/backend/internal/domain"
)

type Blob struct {
	KeyID      string `json:"key_id"`
	Nonce      []byte `json:"nonce"`
	Ciphertext []byte `json:"ciphertext"`
}
type Cipher struct {
	current string
	keys    map[string]cipher.AEAD
}

func NewCipher(current string, keys map[string][]byte) (*Cipher, error) {
	c := &Cipher{current: current, keys: map[string]cipher.AEAD{}}
	for id, key := range keys {
		if len(key) != 32 {
			return nil, fmt.Errorf("master keys must have 32 bytes")
		}
		b, e := aes.NewCipher(key)
		if e != nil {
			return nil, e
		}
		a, e := cipher.NewGCM(b)
		if e != nil {
			return nil, e
		}
		c.keys[id] = a
	}
	if c.keys[current] == nil {
		return nil, fmt.Errorf("current master key is missing")
	}
	return c, nil
}

func AAD(user, account, provider, kind string) []byte {
	b, _ := json.Marshal([]string{"libseat:v1", user, account, provider, kind})
	return b
}
func (c *Cipher) Seal(plain string, aad []byte) (Blob, error) {
	a := c.keys[c.current]
	nonce := make([]byte, a.NonceSize())
	if _, e := rand.Read(nonce); e != nil {
		return Blob{}, e
	}
	return Blob{c.current, nonce, a.Seal(nil, nonce, []byte(plain), aad)}, nil
}
func (c *Cipher) Open(b Blob, aad []byte) (string, error) {
	a := c.keys[b.KeyID]
	if a == nil || len(b.Nonce) != a.NonceSize() {
		return "", domain.Err(503, "KEY_UNAVAILABLE", "无法解密存储的凭证，请检查密钥配置")
	}
	p, e := a.Open(nil, b.Nonce, b.Ciphertext, aad)
	if e != nil {
		return "", domain.Err(503, "KEY_UNAVAILABLE", "无法解密存储的凭证，请检查密钥配置")
	}
	return string(p), nil
}
func (c *Cipher) CurrentKeyID() string { return c.current }

func Token() string {
	b := make([]byte, 32)
	if _, e := rand.Read(b); e != nil {
		panic("cryptographic entropy unavailable")
	}
	return base64.RawURLEncoding.EncodeToString(b)
}
func ID(prefix string) string {
	b := make([]byte, 16)
	if _, e := rand.Read(b); e != nil {
		panic("cryptographic entropy unavailable")
	}
	b[6] = (b[6] & 15) | 64
	b[8] = (b[8] & 63) | 128
	return fmt.Sprintf("%s%x-%x-%x-%x-%x", prefix, b[:4], b[4:6], b[6:8], b[8:10], b[10:])
}
func Hash(s string) string { h := sha256.Sum256([]byte(s)); return hex.EncodeToString(h[:]) }
func Fingerprint(key []byte, s []byte) string {
	h := hmac.New(sha256.New, key)
	h.Write(s)
	return hex.EncodeToString(h.Sum(nil))
}
func Equal(a, b string) bool { return hmac.Equal([]byte(a), []byte(b)) }

type Cursor struct {
	Scope string `json:"s"`
	User  string `json:"u"`
	At    int64  `json:"a"`
	ID    string `json:"i"`
}

func EncodeCursor(key []byte, c Cursor) string {
	b, _ := json.Marshal(c)
	return base64.RawURLEncoding.EncodeToString(b) + "." + Fingerprint(key, b)
}
func DecodeCursor(key []byte, text, user, scope string) (Cursor, error) {
	var c Cursor
	for i := range text {
		if text[i] != '.' {
			continue
		}
		b, e := base64.RawURLEncoding.DecodeString(text[:i])
		if e != nil || len(b) > 1024 || !Equal(Fingerprint(key, b), text[i+1:]) {
			break
		}
		if json.Unmarshal(b, &c) != nil || c.User != user || c.Scope != scope {
			break
		}
		return c, nil
	}
	return c, domain.Invalid("cursor 无效或不属于此查询")
}

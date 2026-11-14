package auth_test

import (
	"bytes"
	"encoding/base64"
	"testing"

	"libseat/backend/internal/auth"
)

func TestCipherRoundTripTamperingAADAndWrongKey(t *testing.T) {
	c, e := auth.NewCipher("a", map[string][]byte{"a": bytes.Repeat([]byte{1}, 32)})
	if e != nil {
		t.Fatal(e)
	}
	aad := auth.AAD("user", "account", "lnu", "password")
	v, e := c.Seal("synthetic-private-password", aad)
	if e != nil {
		t.Fatal(e)
	}
	if s, e := c.Open(v, aad); e != nil || s != "synthetic-private-password" {
		t.Fatal(s, e)
	}
	for _, bad := range [][]byte{auth.AAD("other", "account", "lnu", "password"), auth.AAD("user", "other", "lnu", "password"), auth.AAD("user", "account", "lnu", "token")} {
		if _, e := c.Open(v, bad); e == nil {
			t.Fatal("AAD swap accepted")
		}
	}
	wrong, _ := auth.NewCipher("a", map[string][]byte{"a": bytes.Repeat([]byte{2}, 32)})
	if _, e := wrong.Open(v, aad); e == nil {
		t.Fatal("wrong key accepted")
	}
	v.Ciphertext[0] ^= 1
	if _, e := c.Open(v, aad); e == nil {
		t.Fatal("tampering accepted")
	}
}
func TestCipherKeyringAndRandomNonce(t *testing.T) {
	old, _ := auth.NewCipher("old", map[string][]byte{"old": bytes.Repeat([]byte{1}, 32)})
	aad := auth.AAD("u", "a", "lnu", "token")
	a, _ := old.Seal("token", aad)
	b, _ := old.Seal("token", aad)
	if bytes.Equal(a.Nonce, b.Nonce) {
		t.Fatal("nonce reused")
	}
	next, _ := auth.NewCipher("new", map[string][]byte{"old": bytes.Repeat([]byte{1}, 32), "new": bytes.Repeat([]byte{2}, 32)})
	if _, e := next.Open(a, aad); e != nil {
		t.Fatal(e)
	}
	v, _ := next.Seal("token", aad)
	if v.KeyID != "new" {
		t.Fatal(v.KeyID)
	}
}
func TestOpaqueTokensAndBoundCursors(t *testing.T) {
	seen := map[string]bool{}
	for i := 0; i < 100; i++ {
		s := auth.Token()
		b, e := base64.RawURLEncoding.DecodeString(s)
		if e != nil || len(b) != 32 || seen[s] || auth.Hash(s) == s {
			t.Fatal("invalid token")
		}
		seen[s] = true
	}
	key := bytes.Repeat([]byte{7}, 32)
	text := auth.EncodeCursor(key, auth.Cursor{Scope: "tasks:a", User: "user", At: 123, ID: "id"})
	if _, e := auth.DecodeCursor(key, text, "user", "tasks:a"); e != nil {
		t.Fatal(e)
	}
	for _, pair := range [][2]string{{"other", "tasks:a"}, {"user", "tasks:b"}} {
		if _, e := auth.DecodeCursor(key, text, pair[0], pair[1]); e == nil {
			t.Fatal("cursor escaped owner/scope")
		}
	}
	if _, e := auth.DecodeCursor(key, text+"x", "user", "tasks:a"); e == nil {
		t.Fatal("tampered cursor")
	}
}

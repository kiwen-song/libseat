package main

import (
	"crypto/rand"
	"encoding/base64"
	"fmt"
	"libseat/backend/internal/auth"
)

func key() string {
	b := make([]byte, 32)
	if _, e := rand.Read(b); e != nil {
		panic("cryptographic entropy unavailable")
	}
	return base64.StdEncoding.EncodeToString(b)
}
func main() {
	fmt.Println("MASTER_KEY_ID=v1")
	fmt.Println("MASTER_KEY=" + key())
	fmt.Println("IDEMPOTENCY_HMAC_KEY=" + key())
	fmt.Println("OPS_TOKEN=" + auth.Token())
	fmt.Println("OCR_INTERNAL_TOKEN=" + auth.Token())
}

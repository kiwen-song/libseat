package migrations

import "embed"

// Files are immutable once applied. Repository migration checks SHA-256.
//
//go:embed *.sql
var Files embed.FS

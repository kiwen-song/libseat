// Command apidoc regenerates api/openapi.yaml and docs/api.md from the
// executable route table. Run from backend-go/: go run ./cmd/apidoc
package main

import (
	"fmt"
	"os"

	"libseat/backend/internal/httpapi"
)

func main() {
	files := map[string]string{"api/openapi.yaml": httpapi.OpenAPIYAML(), "docs/api.md": httpapi.MarkdownReference()}
	for path, content := range files {
		if e := os.WriteFile(path, []byte(content), 0o644); e != nil {
			fmt.Fprintln(os.Stderr, e)
			os.Exit(1)
		}
		fmt.Println("wrote", path)
	}
}

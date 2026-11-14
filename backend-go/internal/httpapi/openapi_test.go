package httpapi

import (
	"encoding/json"
	"os"
	"regexp"
	"strings"
	"testing"
)

func TestGeneratedAPIDocumentsAreCurrent(t *testing.T) {
	for path, want := range map[string]string{"../../api/openapi.yaml": OpenAPIYAML(), "../../docs/api.md": MarkdownReference()} {
		got, e := os.ReadFile(path)
		if e != nil {
			t.Fatalf("read %s: %v (run go run ./cmd/apidoc)", path, e)
		}
		if string(got) != want {
			t.Fatalf("%s is stale; run go run ./cmd/apidoc in backend-go/", path)
		}
	}
}

func TestEveryRouteDocumentedAndEveryDocumentedRouteImplemented(t *testing.T) {
	doc := MarkdownReference()
	spec := OpenAPIYAML()
	implemented := map[string]bool{}
	for _, r := range Routes() {
		key := r.Method + " " + fullPath(r.Path)
		implemented[key] = true
		if !strings.Contains(doc, "### "+r.Method+" `"+fullPath(r.Path)+"`") {
			t.Errorf("docs/api.md lacks %s", key)
		}
		if !strings.Contains(spec, "operationId: \""+r.ID+"\"") {
			t.Errorf("openapi lacks %s", r.ID)
		}
	}
	for _, m := range regexp.MustCompile("(?m)^### (GET|POST|PUT|PATCH|DELETE) `([^`]+)`").FindAllStringSubmatch(doc, -1) {
		if !implemented[m[1]+" "+m[2]] {
			t.Errorf("documented route %s %s is not implemented", m[1], m[2])
		}
	}
}

func TestOpenAPIHasNoDanglingReferences(t *testing.T) {
	g := newGenerator()
	doc, _ := g.build()
	raw, e := json.Marshal(doc)
	if e != nil {
		t.Fatal(e)
	}
	for _, m := range regexp.MustCompile(`#/components/(schemas|parameters)/([A-Za-z0-9_]+)`).FindAllStringSubmatch(string(raw), -1) {
		if m[1] == "schemas" {
			if _, ok := g.components[m[2]]; !ok {
				t.Errorf("dangling schema reference %s", m[2])
			}
		} else if !strings.Contains(string(raw), `"`+m[2]+`":{"name"`) {
			t.Errorf("dangling parameter reference %s", m[2])
		}
	}
	for name, s := range g.components {
		if s == nil {
			t.Errorf("schema %s was reserved but never built", name)
		}
	}
}

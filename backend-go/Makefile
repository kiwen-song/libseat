# 在仓库根目录运行。需要 Go 1.27.3；Python 检查使用 .venv。
GO ?= go
PY ?= .venv/bin/python

.PHONY: build test race vet fmt fmt-check check docs docs-check py-venv py-test openapi-check run-dev keys backup migrate docker

build:
	CGO_ENABLED=0 $(GO) build -trimpath -o bin/ ./cmd/...

test:
	$(GO) test ./...

race:
	$(GO) test -race ./...

vet:
	$(GO) vet ./...

fmt:
	gofmt -w .

fmt-check:
	@out=$$(gofmt -l .); if [ -n "$$out" ]; then echo "gofmt needed:"; echo "$$out"; exit 1; fi

docs:
	$(GO) run ./cmd/apidoc

docs-check:
	$(GO) test ./internal/httpapi -run 'TestGeneratedAPIDocumentsAreCurrent|TestEveryRouteDocumented|TestOpenAPIHasNoDanglingReferences'

py-venv:
	python3 -m venv --without-pip .venv
	python3 -m pip --python $(PY) install -r ocr/requirements.txt openapi-spec-validator

py-test:
	$(PY) -m unittest discover -s ocr -v

openapi-check:
	$(PY) -c "from openapi_spec_validator import validate; from openapi_spec_validator.readers import read_from_filename; validate(read_from_filename('api/openapi.yaml')[0]); print('openapi ok')"

check: fmt-check vet test race docs-check py-test openapi-check

keys:
	$(GO) run ./cmd/keygen

migrate:
	$(GO) run ./cmd/migrate

backup:
	$(GO) run ./cmd/backup --output var/backup-$$(date +%Y%m%d-%H%M%S).db

run-dev:
	set -a; . ./.env; set +a; $(GO) run ./cmd/server

docker:
	docker compose build

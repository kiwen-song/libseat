# Go API 镜像：无 CGO 静态构建，非 root 运行。
FROM golang:1.27.3-bookworm AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /out/libseat-server ./cmd/server \
 && CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /out/libseat-migrate ./cmd/migrate \
 && CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /out/libseat-backup ./cmd/backup

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build /usr/local/go/lib/time/zoneinfo.zip /zoneinfo.zip
ENV ZONEINFO=/zoneinfo.zip \
    HTTP_ADDR=0.0.0.0:7790 \
    DATABASE_PATH=/data/libseat.db
COPY --from=build /out/ /usr/local/bin/
USER nonroot:nonroot
VOLUME ["/data"]
EXPOSE 7790
HEALTHCHECK --interval=30s --timeout=3s --start-period=10s --retries=3 CMD ["/usr/local/bin/libseat-server", "healthcheck"]
STOPSIGNAL SIGTERM
ENTRYPOINT ["/usr/local/bin/libseat-server"]

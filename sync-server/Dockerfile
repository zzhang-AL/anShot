# 多阶段极简静态编译：构建阶段始终在宿主机原生架构交叉编译（避免 QEMU 模拟编译耗时），最终镜像仅约 10MB，运行内存占用约 8~15MB
FROM --platform=$BUILDPLATFORM golang:1.22-alpine AS builder
ARG TARGETOS=linux
ARG TARGETARCH
WORKDIR /src
COPY go.mod ./
COPY *.go ./
COPY web ./web
RUN CGO_ENABLED=0 GOOS=${TARGETOS:-linux} GOARCH=${TARGETARCH:-$(go env GOARCH)} go build -trimpath -ldflags="-s -w" -o /out/anshot-sync-server .

FROM alpine:3.20
RUN apk add --no-cache ca-certificates tzdata && adduser -D -H -u 10001 anshot
WORKDIR /app
COPY --from=builder /out/anshot-sync-server /app/anshot-sync-server
RUN mkdir -p /data && chown -R anshot:anshot /data
USER anshot
EXPOSE 8787
ENV ANSHOT_SYNC_ADDR=:8787 \
    ANSHOT_SYNC_DATA=/data \
    ANSHOT_SYNC_MAX_ITEMS=300 \
    ANSHOT_SYNC_MAX_BLOB_MB=15 \
    ANSHOT_SYNC_MAX_ROOM_MB=512
VOLUME ["/data"]
ENTRYPOINT ["/app/anshot-sync-server"]

# syntax=docker/dockerfile:1
ARG GO_VERSION=1.26

# =============================================================================
# Builder
# =============================================================================
FROM --platform=$BUILDPLATFORM golang:${GO_VERSION} AS builder

# Ref: https://www.docker.com/blog/faster-multi-platform-builds-dockerfile-cross-compilation-guide/
ARG TARGETOS
ARG TARGETARCH

WORKDIR /app

RUN --mount=type=secret,id=HARNESS_CODE_HARNESS0_TOKEN,env=HARNESS_CODE_HARNESS0_TOKEN \
    if [ -n "${HARNESS_CODE_HARNESS0_TOKEN}" ]; then \
      echo "machine git0.harness.io login git password ${HARNESS_CODE_HARNESS0_TOKEN}" >> ~/.netrc; \
      go env -w GOPRIVATE=git0.harness.io; \
    fi

COPY --link hsa-repo-scan/go.mod hsa-repo-scan/go.sum ./
RUN go mod download

COPY --link hsa-repo-scan/ .

RUN go generate ./...
RUN GOOS=${TARGETOS} GOARCH=${TARGETARCH} CGO_ENABLED=0 \
    go build -buildvcs=false -ldflags "-s -w" -o hsa-repo-scan-plugin ./cmd/repo-scan

# =============================================================================
# Debug (includes dlv debugger on port 40000)
# =============================================================================
FROM golang:${GO_VERSION} AS debug

RUN go install github.com/go-delve/delve/cmd/dlv@latest

WORKDIR /app
COPY --link --from=builder /app/hsa-repo-scan-plugin .
COPY --link --from=builder --chmod=755 /app/repo-scan-entrypoint.sh /entrypoint.sh

EXPOSE 40000
ENTRYPOINT ["dlv", "--listen=:40000", "--headless=true", "--api-version=2", "exec", "/app/hsa-repo-scan-plugin", "--", "scan"]

# =============================================================================
# Production
# =============================================================================
FROM gcr.io/distroless/static-debian13:debug AS prod

COPY --link --from=builder /app/hsa-repo-scan-plugin /bin/hsa-repo-scan-plugin

ENTRYPOINT ["/bin/hsa-repo-scan-plugin", "scan"]

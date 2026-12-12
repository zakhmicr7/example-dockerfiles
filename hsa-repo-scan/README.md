# hsa-plugins

Go monorepo for HSA (Harness Secure Artifact) CI plugins. Plugins run as containerized Drone-pattern CI steps, configured entirely via environment variables.

## Plugins

| Plugin | Binary | Description |
|--------|--------|-------------|
| `hsa-repo-scan` | `hsa-repo-scan-plugin` | Uploads the Dockerfile + SBOM to HSA Core and registers the produced artifact |

## hsa-repo-scan

Runs in the build stage with a checked-out repo, a Dockerfile, and an SBOM (SPDX 2.x JSON or syft-json) on disk. Uploads both files to HSA Core, ingests the Dockerfile metadata, and registers the artifact (image identity + SBOM ref + package count). CVE data is reported separately by the remediation pipeline via `IngestRemediation`.

### How It Works

```
PLUGIN_* / HARNESS_* env vars
    ↓
cmd/repo-scan/main.go        — urfave/cli "scan" subcommand
    ↓
plugin/repo-scan/plugin.go   — builds WorkflowV2, executes
    ↓
Steps:
  1. UploadDockerfile     — POST Dockerfile to HSA Core, returns fileId
  2. UploadSbom           — POST SBOM to HSA Core, returns fileId
  3. IngestDockerfile     — POST /ingest/dockerfile (refs Dockerfile fileId)
  4. IngestArtifactScan   — POST /ingest/artifact-scan (image + sbomRefs + packageCount)
```

### Environment Variables

| Variable | Required | Description |
|----------|----------|-------------|
| `PLUGIN_HSA_ENDPOINT` | Yes | HSA Core service URL |
| `PLUGIN_HSA_TOKEN` | Yes | Service account Bearer token |
| `PLUGIN_DOCKERFILE_PATH` | Yes | Absolute path to the Dockerfile |
| `PLUGIN_SBOM_PATH` | Yes | Absolute path to the SBOM (SPDX 2.x JSON or syft-json) |
| `PLUGIN_CONTEXT_PATH` | No | Docker build context (default `.`) |
| `PLUGIN_IMAGE_REGISTRY` | Yes | Image registry host (e.g. `ghcr.io`) |
| `PLUGIN_IMAGE_NAME` | Yes | Image name (e.g. `org/foo`) |
| `PLUGIN_IMAGE_TAG` | Yes | Image tag |
| `PLUGIN_IMAGE_DIGEST` | Yes | Image digest (`sha256:...`) |
| `PLUGIN_PLATFORM_OS` | No | Platform OS (default `linux`) |
| `PLUGIN_PLATFORM_ARCH` | No | Platform architecture (default `amd64`) |
| `PLUGIN_PLATFORM_VARIANT` | No | Platform variant (e.g. `v8`) |
| `HARNESS_ACCOUNT_ID` | Yes | Harness account ID |
| `HARNESS_ORG_ID` | Yes | Harness org ID |
| `HARNESS_PROJECT_ID` | Yes | Harness project ID |
| `HARNESS_PIPELINE_ID` | No | Harness pipeline ID |
| `HARNESS_EXECUTION_ID` | No | Pipeline execution ID |
| `CI_REPO` | Yes | Repository name (e.g. `org/my-repo`) |
| `CI_REPO_LINK` | No | Full repository URL |
| `CI_COMMIT_BRANCH` | Yes | Git branch name |
| `PLUGIN_CONNECTOR_REF` | No | Harness connector reference for the source repo |

## Development

### Prerequisites

- Go 1.26+
- [Task](https://taskfile.dev) (`go install github.com/go-task/task/v3/cmd/task@latest`)
- Docker (for image builds)
- golangci-lint (install via `task install-tools`)

### Build

```bash
# Compile binary (host OS/arch)
task compile-repo-scan

# Compile all plugins
task compile
```

### Test

```bash
task test
task check-coverage   # enforces 80% threshold
```

### Lint

```bash
task lint
```

### Docker Image

```bash
# Build prod image
task repo-scan-image-prod

# Build debug image (includes dlv on port 40000)
task repo-scan-image-debug

# Build with custom tag and push
./scripts/build-docker.sh repo-scan --tag v0.1.0 --registry harness/hsa --push

# Build all services
./scripts/build-docker.sh all --tag latest
```

### Run Locally

```bash
task compile-repo-scan

PLUGIN_HSA_ENDPOINT=http://localhost:8080 \
PLUGIN_HSA_TOKEN=test-token \
PLUGIN_DOCKERFILE_PATH=$(pwd)/testdata/Dockerfile \
PLUGIN_SBOM_PATH=$(pwd)/testdata/sbom.spdx.json \
PLUGIN_IMAGE_REGISTRY=ghcr.io \
PLUGIN_IMAGE_NAME=acme/my-app \
PLUGIN_IMAGE_TAG=v1.0.0 \
PLUGIN_IMAGE_DIGEST=sha256:0000000000000000000000000000000000000000000000000000000000000000 \
HARNESS_ACCOUNT_ID=acc-123 \
HARNESS_ORG_ID=org-456 \
HARNESS_PROJECT_ID=proj-789 \
CI_REPO=acme/my-app \
CI_COMMIT_BRANCH=main \
./hsa-repo-scan-plugin scan
```

## Project Structure

```
hsa-plugins/
├── cmd/
│   └── repo-scan/          # CLI entrypoint (urfave/cli)
├── plugin/
│   └── repo-scan/
│       ├── plugin.go        # Plugin struct + Scan() entry
│       └── internal/workflow/steps/
│           ├── upload.go                  # Shared uploadFile helper + UploadOutput
│           ├── upload_dockerfile.go       # Step 1
│           ├── upload_sbom.go             # Step 2
│           ├── ingest.go                  # Step 3 — IngestDockerfile
│           ├── ingest_artifact_scan.go    # Step 4 — IngestArtifactScan
│           └── sbom/sbom.go               # SBOM package count (SPDX 2.x, syft-json)
├── common/
│   ├── workflow/            # WorkflowV2 engine + Step interfaces
│   └── api/hsa/             # HSA Core HTTP client (wrapper + oapi-codegen output)
├── docker/repo-scan/        # Multi-stage Dockerfile
├── scripts/
│   ├── build-docker.sh      # Docker image builder
│   └── release-branch.sh    # Release branch + version bump automation
├── testdata/                # Sample Dockerfiles for local testing
├── Taskfile.yml
└── build.properties         # Version + Go version
```

## Release

```bash
# Create release branch and bump version
RELEASE_TYPE=minor ./scripts/release-branch.sh

# Valid RELEASE_TYPE values: major, minor, patch
```

The script checks that all hotfixes in release branches are reflected in `develop`, bumps `build.properties`, pushes both `develop` and the new `release/X.Y.x` branch, and triggers the HSA pipeline webhook + Slack notification.

## Architecture

See [HSA-Plugin-Architecture.md](HSA-Plugin-Architecture.md) for the full plugin design specification.

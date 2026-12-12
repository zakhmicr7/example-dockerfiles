# HSA Plugin Architecture

> Extracted from HSA Detailed System Architecture v1.0 (2026-05-11)
> Scope: `hsa-plugins` repo — Dockerfile Scanner Plugin + Image Scanner Plugin

---

## Table of Contents

1. [Overview](#1-overview)
2. [Plugin Summary](#2-plugin-summary)
3. [HSA Dockerfile Scanner Plugin](#3-hsa-dockerfile-scanner-plugin)
4. [HSA Image Scanner Plugin](#4-hsa-image-scanner-plugin)
5. [Hybrid Integration with SCS/STO](#5-hybrid-integration-with-scssto)
6. [Plugin Release & Deployment](#6-plugin-release--deployment)
7. [Plugin → Core API Contract](#7-plugin--core-api-contract)

---

## 1. Overview

HSA plugins are containerized CI steps (Drone plugin pattern) that run in customer CI pipelines. They are the **primary data source** for HSA Core — independent of SCS/STO licenses.

```mermaid
graph TB
    subgraph "CI/CD Pipeline (Customer)"
        P1[HSA Dockerfile<br/>Scanner Plugin]
        P2[HSA Image<br/>Scanner Plugin]
        P3[SCS/STO Steps<br/>existing]
    end

    subgraph "HSA Core Service"
        API[API Controller]
    end

    P1 -->|metadata| API
    P2 -->|scan results| API
    P3 -->|events — enrichment only| API
```

---

## 2. Plugin Summary

| Component | Type | MVP | Description |
|-----------|------|-----|-------------|
| HSA Dockerfile Scanner Plugin | CI Step (Container) | Yes | Extracts base image, components, FROM instructions from Dockerfile |
| HSA Image Scanner Plugin | CI Step (Container) | Yes | Scans image layers, identifies base image (nearest match), SBOM generation |

**Key properties:**
- Independent release cycle (weekly) — no dependency on SCS/STO release
- HSA license only — customers do NOT need SCS/STO license
- Docker images: `harness/hsa-dockerfile-scanner:latest`, `harness/hsa-image-scanner:latest`
- Config via env vars (Drone plugin pattern)

---

## 3. HSA Dockerfile Scanner Plugin

**Runtime:** Containerized CI step (Drone plugin pattern)
**Trigger:** Runs in customer CI pipeline alongside existing SCS/STO steps

### Pipeline Position

```mermaid
graph LR
    subgraph "CI Pipeline"
        A[Code Checkout] --> B[HSA Dockerfile<br/>Scanner Step]
        B --> C[Build Step]
        C --> D[STO Scan Step]
    end

    subgraph "HSA Dockerfile Scanner"
        B --> P1[Parse Dockerfile]
        P1 --> P2[Extract FROM<br/>instructions]
        P2 --> P3[Resolve base<br/>image tags]
        P3 --> P4[Identify packages<br/>RUN apt-get/apk/pip]
        P4 --> P5[Detect multi-stage<br/>build patterns]
        P5 --> P6[Emit metadata<br/>to HSA Core]
    end
```

### Input (Environment Variables)

| Variable | Required | Description |
|----------|----------|-------------|
| `PLUGIN_DOCKERFILE_PATH` | Yes | Path to Dockerfile (relative to repo root) |
| `PLUGIN_HSA_ENDPOINT` | Yes | HSA Core Service URL |
| `PLUGIN_HSA_TOKEN` | Yes | Service account token |
| `PLUGIN_REPO_URL` | No | Source repo URL (for image-repo linking) |
| `PLUGIN_PIPELINE_ID` | Auto | Harness pipeline identifier |
| `PLUGIN_CONNECTOR_REF` | No | AR connector for base image resolution |

### Output (Metadata Payload)

Emitted to `POST /api/v1/ingest/dockerfile` on HSA Core.

```json
{
  "dockerfile_path": "Dockerfile",
  "repo_url": "https://github.com/org/app",
  "pipeline_id": "pipeline-123",
  "base_images": [
    {
      "stage": "builder",
      "image": "python",
      "tag": "3.11-slim-bookworm",
      "digest": "sha256:abc...",
      "distro": "debian-bookworm",
      "line_number": 1
    }
  ],
  "packages": [
    {
      "manager": "apt",
      "name": "libssl3",
      "version_constraint": null,
      "line_number": 5
    },
    {
      "manager": "pip",
      "name": "requests",
      "version_constraint": ">=2.31.0",
      "line_number": 12
    }
  ],
  "build_stages": ["builder", "runtime"],
  "multi_stage": true
}
```

### Multi-Stage Dockerfile Handling

Plugin parses all stages. Identifies which base images end up in final (runtime) stage. Remediation targets runtime stage base image. Builder stage base images tracked but deprioritized.

---

## 4. HSA Image Scanner Plugin

**Runtime:** Containerized CI step or AR-triggered pipeline
**Purpose:** Analyze built image layers, identify base image via nearest-match, generate SBOM

### Processing Pipeline

```mermaid
graph LR
    subgraph "HSA Image Scanner"
        I1[Pull Image] --> I2[Decompose Layers]
        I2 --> I3[Match Base Image<br/>layer diffID comparison]
        I3 --> I4[Extract Installed<br/>Packages]
        I4 --> I5[Generate SBOM<br/>CycloneDX/SPDX]
        I5 --> I6[Run Vuln Scan<br/>Grype/Trivy]
        I6 --> I7[Emit Results<br/>to HSA Core]
    end
```

### Base Image Matching

Two methods:
1. **Dockerfile Scanner** reads FROM instruction directly — 100% accurate
2. **Image Scanner** compares layer diffIDs against known base image layer sets — probabilistic, confidence score typically >95% for common base images

### Output

Emitted to `POST /api/v1/ingest/image-scan` on HSA Core.

```json
{
  "image_ref": "myapp:v1.2.3",
  "image_digest": "sha256:def...",
  "detected_base_image": {
    "image": "python",
    "tag": "3.11-slim-bookworm",
    "confidence": 0.95,
    "match_method": "layer_diffid"
  },
  "os_packages": [
    {"name": "openssl", "version": "3.0.11-1~deb12u2", "type": "deb"}
  ],
  "language_packages": [
    {"name": "requests", "version": "2.31.0", "type": "pip"}
  ],
  "sbom_ref": "s3://hsa-artifacts/sbom/myapp-v1.2.3.cdx.json",
  "vulnerability_summary": {
    "critical": 2, "high": 5, "medium": 12, "low": 8
  }
}
```

---

## 5. Hybrid Integration with SCS/STO

HSA plugins are primary data source. SCS/STO provide enrichment via events — not required.

```mermaid
graph TB
    subgraph "Primary Path (HSA Plugins)"
        HSA_DF[HSA Dockerfile Scanner] -->|metadata| HSA_CORE[HSA Core]
        HSA_IMG[HSA Image Scanner] -->|SBOM + vulns| HSA_CORE
    end

    subgraph "Enrichment Path (SCS/STO Events)"
        SCS_RSPM[SCS RSPM] -->|composition data| EVT_BUS[Event Bus<br/>Kafka]
        STO_SCAN[STO Scan Results] -->|vuln details| EVT_BUS
        EVT_BUS -->|consume| HSA_CORE
    end

    subgraph "Reverse Integration (AR)"
        AR_PIPE[AR Scan Pipeline] -->|image events| EVT_BUS
        HSA_CORE -->|hardened image| AR[Artifact Registry]
    end

    style HSA_DF fill:#4CAF50,color:#fff
    style HSA_IMG fill:#4CAF50,color:#fff
    style SCS_RSPM fill:#FF9800,color:#fff
    style STO_SCAN fill:#FF9800,color:#fff
```

| Path | Source | Data | MVP |
|------|--------|------|-----|
| **Primary** | HSA Dockerfile Scanner | Base image, components, build instructions | Yes |
| **Primary** | HSA Image Scanner | SBOM, vuln summary, layer analysis | Yes |
| **Enrichment** | SCS/RSPM events | Docker image composition, attestations | Yes |
| **Enrichment** | STO scan completion events | Detailed vulnerability data, EPSS scores | Yes |
| **Enrichment** | AR image events | New image push, tag updates | Yes |
| **Reverse** | HSA → AR | Publish hardened images | Phase 2 |

---

## 6. Plugin Release & Deployment

| Aspect | HSA Plugins | SCS/STO Plugins |
|--------|-------------|-----------------|
| **Release cycle** | Independent (weekly) | Bi-weekly (coordinated) |
| **License dependency** | HSA license only | SCS/STO license required |
| **Docker image** | `harness/hsa-dockerfile-scanner:latest` | `harness/ssca-orchestration:latest` |
| **Runtime** | Harness CI step container | Harness CI step container |
| **Config** | Env vars (Drone pattern) | Env vars (Drone pattern) |
| **Update** | Customer controls version pin | Tied to SCS/STO release |

---

## 7. Plugin → Core API Contract

Both plugins send data to HSA Core ingestion endpoints.

### Endpoints

| Method | Path | Plugin |
|--------|------|--------|
| `POST` | `/api/v1/ingest/dockerfile` | Dockerfile Scanner |
| `POST` | `/api/v1/ingest/image-scan` | Image Scanner |
| `POST` | `/api/v1/ingest/sbom` | Image Scanner (SBOM) |

### Auth

Service account token via `PLUGIN_HSA_TOKEN` env var. Passed as `Authorization: Bearer <token>`.

### Full Ingestion Flow

```mermaid
sequenceDiagram
    participant Dev as Developer
    participant CI as CI Pipeline
    participant Plugin as HSA Plugin
    participant Core as HSA Core
    participant DB as Write DB

    Dev->>CI: Push code / trigger pipeline
    CI->>Plugin: Execute plugin step
    Plugin->>Plugin: Parse Dockerfile / analyze image layers
    Plugin->>Core: POST /api/v1/ingest/dockerfile (or /image-scan)
    Core->>Core: Normalize metadata
    Core->>Core: Match/create BaseImageEntity
    Core->>Core: Link image → repo → pipeline
    Core->>DB: Upsert ImageTracking + packages
    Core->>Core: Evaluate CVEs + compute upgrade paths
    Core-->>Dev: Dashboard shows tracking + recommendations
```

### POST /api/v1/ingest/dockerfile — Request/Response

```json
// Request
{
  "account_id": "acc-123",
  "org_id": "org-456",
  "project_id": "proj-789",
  "pipeline_id": "pipe-abc",
  "execution_id": "exec-def",
  "dockerfile_path": "Dockerfile",
  "repo_url": "https://github.com/org/app",
  "base_images": [
    {
      "stage": "runtime",
      "image": "python",
      "tag": "3.11-slim-bookworm",
      "digest": "sha256:abc123...",
      "distro": "debian-bookworm",
      "line_number": 1
    }
  ],
  "packages": [
    {"manager": "apt", "name": "libssl3", "version_constraint": null},
    {"manager": "pip", "name": "requests", "version_constraint": ">=2.31.0"}
  ]
}

// Response
{
  "tracking_id": "trk-xyz",
  "base_image_status": {
    "image": "python:3.11-slim-bookworm",
    "cve_summary": {"critical": 1, "high": 3, "medium": 8},
    "upgrade_available": true,
    "recommended_tag": "python:3.11.12-slim-bookworm"
  },
  "remediations_created": 1
}
```

---

## Appendix: Glossary

| Term | Definition |
|------|-----------|
| **HSA** | Harness Secure Artifact — the module these plugins feed into |
| **Bump** | Version upgrade to base image or package with existing fix |
| **Base Image** | Docker image referenced in FROM instruction |
| **RSPM** | Repository Security Posture Management (SCS feature) |
| **VEX** | Vulnerability Exploitability eXchange |
| **AR** | Artifact Registry (Harness module) |
| **STO** | Security Testing Orchestration (Harness module) |
| **SCS** | Software Supply Chain Security (Harness module) |
| **PURL** | Package URL — standard package identifier |
| **SBOM** | Software Bill of Materials |
| **diffID** | Layer content hash used for base image matching |

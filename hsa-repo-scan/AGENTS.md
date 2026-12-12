# AGENTS.md — Coding Agent Guide for hsa-plugins

This file is the primary orientation document for AI coding agents working in this repo. Read it before making any changes.

---

## What This Repo Does

Go monorepo of HSA (Harness Secure Artifact) CI plugins. Each plugin is a containerized Drone-pattern step configured entirely via `PLUGIN_*` and `HARNESS_*` environment variables. Plugins collect security metadata from a pipeline run and POST it to HSA Core.

**Current plugin:** `hsa-repo-scan` — runs in the build stage with a checked-out repo, a Dockerfile, and an SBOM (SPDX 2.x JSON or syft-json) on disk. It uploads the Dockerfile and SBOM to HSA Core, ingests the Dockerfile metadata, and registers the artifact (image identity + SBOM ref + package count). CVE data is reported separately by the remediation pipeline via `IngestRemediation`.

---

## Repo Layout

```
hsa-plugins/
├── cmd/
│   └── repo-scan/
│       ├── main.go          # urfave/cli app entry; loads .env; defines "scan" subcommand
│       └── action.go        # scanFlags() + runScan(): CLI flag → Plugin struct → p.Scan()
├── plugin/
│   └── repo-scan/
│       ├── plugin.go        # Plugin struct (all config fields) + Scan() builds+runs WorkflowV2
│       └── internal/workflow/steps/
│           ├── upload.go                  # Shared uploadFile helper + UploadOutput type
│           ├── upload_dockerfile.go       # Step 1 — POST Dockerfile to UploadFile
│           ├── upload_sbom.go             # Step 2 — POST SBOM to UploadFile
│           ├── ingest.go                  # Step 3 — POST IngestDockerfile (refs Dockerfile fileId)
│           ├── ingest_artifact_scan.go    # Step 4 — POST IngestArtifactScan (image + sbomRefs + packageCount)
│           └── sbom/sbom.go               # SBOM package count (SPDX 2.x JSON, syft-json, in-toto envelopes)
├── common/
│   ├── workflow/
│   │   ├── step.go           # Step interface
│   │   ├── workflow_step.go  # StepsV2 interface (extends Step with ExecuteV2)
│   │   ├── executor_v2.go    # WorkflowV2 engine
│   │   └── failure.go        # Failure interface for per-step error handlers
│   └── api/
│       ├── hsa/
│       │   ├── client.go     # Wrapper: X-Harness-Token auth + multipart encoding
│       │   └── hsacore/      # oapi-codegen output — types + ClientWithResponses
├── docker/repo-scan/
│   └── Dockerfile            # Multi-stage: builder → debug (dlv port 40000) → prod (ubuntu:24.04)
├── scripts/
│   ├── build-docker.sh       # Docker image builder; reads build.properties for version/go-version
│   └── release-branch.sh     # Version bump, release branch creation, webhook + Slack trigger
├── testdata/
│   └── Dockerfile            # Multi-stage Python Dockerfile for local smoke testing
├── Taskfile.yml              # Build automation (compile, test, lint, docker)
├── build.properties          # build.major/minor/patch + go.version
└── jira-projects.txt         # Jira project keys checked by release-branch.sh (currently: HSA)
```

---

## Core Abstractions

### WorkflowV2 Engine (`common/workflow/`)

Steps are registered with builder pattern and executed in order. Each step receives the full `Plugin` struct as `context` and the accumulated `map[string]any` of previous step outputs.

```go
// Step interface — all steps must implement
type Step interface {
    GetName() string
    CanExecute() bool          // return false to skip
    Init(context any)          // called before CanExecute; use automapper here
    GetSubSteps() []Step       // nil for most steps
    BreakExecutionOnError() bool
    Execute(previousInput any) (any, error)  // used by sub-steps only
}

// StepsV2 — what WorkflowV2 uses
type StepsV2 interface {
    Step
    ExecuteV2(stepOutputs any) (any, error)  // stepOutputs is map[string]any
}
```

**ExecuteV2 contract:**
- `stepOutputs` parameter is always `map[string]any`
- Key = `step.GetName()` of the producing step
- Value = whatever that step returned from `ExecuteV2`
- Steps must type-assert before use: `raw.(map[string]any)["UploadDockerfile"].(*UploadDockerfileOutput)`

**Init + automapper pattern:**
```go
func (s *MyStep) Init(context any) {
    automapper.MapLoose(context, s)  // copies matching field names from Plugin → step struct
}
```
Field names must match exactly between `Plugin` struct and the step struct for automapper to work. If a step needs a field, add it with the same name to the step struct.

**CanExecute:**
```go
func (s *MyStep) CanExecute() bool { return s.SomeField != "" }
```
`Init` is called before `CanExecute`, so fields are populated when the check runs. Return `false` to skip the step.

**Failure handlers:**
```go
wf.OnFailure("StepName", &MyFailureHandler{})
```
Failure handlers implement `Failure` interface: `Init(context any)` + `OnFailure(stepOutputs any, err error)`.

### Plugin Struct (`plugin/repo-scan/plugin.go`)

Single flat struct. All Harness platform context + all plugin config in one place. No nested structs. This is intentional — automapper requires flat field name matching.

When adding new config: add field to `Plugin`, add CLI flag in `cmd/repo-scan/action.go`, set in `runScan()`.

### HSA Core Client (`common/api/hsa/`)

Thin wrapper around an oapi-codegen-generated client. The generated package is `common/api/hsa/hsacore/`; the wrapper (`client.go`) holds the org/project/account scope, sets the `X-Harness-Token` and `Harness-Account` headers, handles multipart upload encoding, and unwraps the `JSON201` response or returns a typed error.

OpenAPI spec is vendored at `common/api/hsa/hsacore/openapi3.yaml` (synced from `hsa-core/gen/http/openapi3.yaml`). To regenerate after a spec sync:

```bash
go generate ./common/api/hsa/hsacore/...
```

Currently exposes `UploadFile`, `IngestDockerfile`, `IngestArtifactScan`. When adding a new HSA Core endpoint: re-sync the spec + regenerate, then add a wrapper method to `client.go` that calls the generated `*WithResponse` method.

**UploadFile multipart note:** oapi-codegen only emits `IngestUploadFileWithBody` for the multipart endpoint (no typed multipart helper). The wrapper accepts `hsacore.IngestUploadFileMultipartRequestBody` and hand-encodes the multipart frame in `encodeUploadFileMultipart`. `openapi_types.File` carries bytes (not a Reader), so callers must read the file fully before calling `UploadFile`.

---

## Adding a New Step

1. Create `plugin/repo-scan/internal/workflow/steps/my_step.go`
2. Implement `StepsV2` interface (all 7 methods + `ExecuteV2`)
3. Add needed fields to struct; use same names as `Plugin` fields
4. `Init`: call `automapper.MapLoose(context, s)`
5. `ExecuteV2`: type-assert `stepOutputs.(map[string]any)`, read prior step outputs by name, return output
6. Register in `plugin/repo-scan/plugin.go` `Scan()` via `.Step(&steps.MyStep{})`

Boilerplate:
```go
package steps

import (
    "github.com/harness/hsa-plugins/common/workflow"
    "github.com/peteprogrammer/go-automapper"
)

type MyStep struct {
    // fields populated by automapper from Plugin
    DockerfilePath string
}

func (s *MyStep) GetName() string              { return "MyStep" }
func (s *MyStep) CanExecute() bool             { return true }
func (s *MyStep) BreakExecutionOnError() bool  { return false }
func (s *MyStep) GetSubSteps() []workflow.Step { return nil }
func (s *MyStep) Execute(previousInput any) (any, error) { return nil, nil }

func (s *MyStep) Init(context any) {
    automapper.MapLoose(context, s)
}

func (s *MyStep) ExecuteV2(stepOutputs any) (any, error) {
    outputs := stepOutputs.(map[string]any)
    _ = outputs  // read prior steps here
    return nil, nil
}
```

---

## Adding a New Plugin

Pattern mirrors `hsa-repo-scan` exactly:

1. `cmd/<plugin-name>/main.go` + `action.go`
2. `plugin/<plugin-name>/plugin.go` — flat `Plugin` struct + entry method (instantiate only the API clients the plugin actually needs — `hsa.Client` is universal)
3. `plugin/<plugin-name>/internal/workflow/steps/` — steps
4. `docker/<plugin-name>/Dockerfile` — copy and adapt
5. Add service to `scripts/build-docker.sh` `case` block
6. Add `task compile-<plugin-name>` to `Taskfile.yml`
7. Add webhook curl to `scripts/release-branch.sh`

---

## Key Invariants

- **Generated clients are vendored.** Don't edit `hsacore.gen.go` by hand — re-sync the spec and regenerate.
- **No nested Plugin struct.** Automapper requires flat field name matching.
- **`BreakExecutionOnError() = true` on all four steps.** Any upload or ingest failure stops the pipeline step.
- **Step ordering contract.** `IngestDockerfile` consumes `UploadDockerfile` output (`fileId` → `dockerfileFileId`); `IngestArtifactScan` consumes both `UploadSbom` (`fileId` → `sbomFileId`) and `IngestDockerfile` (`dockerfileId`). Reorder the workflow and the `stepOutputs` lookups break.
- **`ExecuteV2` receives `map[string]any`, not the raw context.** Don't confuse it with `Execute(previousInput any)` which is the sub-step method (unused for top-level steps).
- **stepOutputs keyed by `GetName()`.** If you rename a step, update all consumers that read its output by name.
- **`DockerfilePath` and `SbomPath` are absolute.** Steps `os.ReadFile` them directly. The plugin doesn't track a workspace root.
- **`BaseImages` sent as empty array.** The schema requires the field; HSA Core persistence ignores it. We send `[]hsacore.IngestBaseImage{}` to satisfy the contract without parsing the Dockerfile.
- **No CVE data in the plugin.** `IngestArtifactScan` carries `image`, `dockerfileId`, `sbomRefs`, `packageCount` only. CVE postures and CVE entries are populated downstream by the remediation pipeline via `IngestRemediation`.
- **Single-platform MVP, slice-shaped.** `SbomRefs` is sent as a length-1 slice so multi-platform support can be added by looping without changing the schema or wrapper.

---

## Build & Verify

```bash
go build ./...          # must pass before any commit
task compile-repo-scan  # produces ./hsa-repo-scan-plugin binary
task test               # go test -race ./...
task lint               # golangci-lint run
```

Required env vars for local run:

- HSA Core: `PLUGIN_HSA_ENDPOINT`, `PLUGIN_HSA_TOKEN`
- Inputs: `PLUGIN_DOCKERFILE_PATH` (absolute), `PLUGIN_SBOM_PATH` (absolute; SPDX 2.x JSON or syft-json), `PLUGIN_CONTEXT_PATH` (Docker build context, default `.`)
- Image identity: `PLUGIN_IMAGE_REGISTRY`, `PLUGIN_IMAGE_NAME`, `PLUGIN_IMAGE_TAG`, `PLUGIN_IMAGE_DIGEST` (`sha256:...`)
- Platform (optional, defaulted): `PLUGIN_PLATFORM_OS` (`linux`), `PLUGIN_PLATFORM_ARCH` (`amd64`), `PLUGIN_PLATFORM_VARIANT`
- Harness platform: `HARNESS_ACCOUNT_ID`, `HARNESS_ORG_ID`, `HARNESS_PROJECT_ID`
- Source control: `CI_REPO`, `CI_COMMIT_BRANCH`

---

## What's Stubbed / Out of Scope

| Item | Location | Notes |
|------|----------|-------|
| Multi-platform images | `IngestArtifactScan` | Single platform derived from `PLATFORM_*` env vars; `SbomRefs` already slice-shaped so the loop drops in without schema changes |
| HSA Core API types | `common/api/hsa/hsacore/hsacore.gen.go` | Generated from `openapi3.yaml`; re-sync from hsa-core when contract changes |
| Release webhooks | `scripts/release-branch.sh` | `TODO_HSA_REPO_SCAN_WEBHOOK_URL` placeholder |
| `hsa-image-scan` plugin | not yet created | Future PR |
| Unit tests | `*_test.go` files | `testdata/Dockerfile` exists; test files not yet written |

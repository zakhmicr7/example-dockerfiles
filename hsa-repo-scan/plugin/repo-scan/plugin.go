package plugin

import (
	"fmt"

	"github.com/harness/hsa-plugins/common/api/hsa"
	"github.com/harness/hsa-plugins/common/workflow"
	"github.com/harness/hsa-plugins/plugin/repo-scan/internal/workflow/steps"
)

type Plugin struct {
	// Harness execution context
	AccountId           string
	OrgId               string
	ProjectId           string
	PipelineId          string
	PipelineExecutionId string
	StageId             string
	StepId              string
	StepExecutionId     string
	PipelineTriggeredBy string
	BuildNumber         string
	CommitId            string
	CommitMessage       string
	CommitAuthor        string

	// HSA Core
	HsaEndpoint string
	HsaToken    string

	// Dockerfile + repo
	DockerfilePath string
	ContextPath    string
	RepoName       string
	RepoUrl        string
	Branch         string
	ConnectorRef   string

	// SBOM + image identity (single-platform for MVP)
	SbomPath        string
	ImageRegistry   string
	ImageName       string
	ImageTag        string
	ImageDigest     string
	PlatformOs      string
	PlatformArch    string
	PlatformVariant string
}

func (p *Plugin) Scan() error {
	hsaClient, err := hsa.NewClient(p.HsaEndpoint, p.HsaToken, hsa.Scope{
		AccountID: p.AccountId,
		OrgID:     p.OrgId,
		ProjectID: p.ProjectId,
	})
	if err != nil {
		return fmt.Errorf("init hsa client: %w", err)
	}

	wf := (workflow.WorkflowV2{}).
		Step(&steps.UploadDockerfile{HsaClient: hsaClient}).
		Step(&steps.UploadSbom{HsaClient: hsaClient}).
		Step(&steps.IngestDockerfile{HsaClient: hsaClient}).
		Step(&steps.IngestArtifactScan{HsaClient: hsaClient})

	_, err = wf.ExecuteV2(p)
	return err
}

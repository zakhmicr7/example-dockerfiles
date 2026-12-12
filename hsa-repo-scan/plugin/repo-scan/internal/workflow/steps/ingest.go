package steps

import (
	"context"
	"fmt"

	"github.com/peteprogrammer/go-automapper"
	"github.com/rs/zerolog/log"

	"github.com/harness/hsa-plugins/common/api/hsa"
	"github.com/harness/hsa-plugins/common/api/hsa/hsacore"
	"github.com/harness/hsa-plugins/common/workflow"
)

type IngestDockerfile struct {
	PipelineId          string
	PipelineExecutionId string
	ConnectorRef        string
	RepoName            string
	RepoUrl             string
	Branch              string
	DockerfilePath      string
	ContextPath         string

	StageId             string
	StepId              string
	BuildNumber         string
	CommitId            string
	CommitMessage       string
	CommitAuthor        string
	PipelineTriggeredBy string

	HsaClient *hsa.Client
}

func (s *IngestDockerfile) GetName() string                        { return "IngestDockerfile" }
func (s *IngestDockerfile) CanExecute() bool                       { return true }
func (s *IngestDockerfile) BreakExecutionOnError() bool            { return true }
func (s *IngestDockerfile) GetSubSteps() []workflow.Step           { return nil }
func (s *IngestDockerfile) Execute(previousInput any) (any, error) { return nil, nil }

func (s *IngestDockerfile) Init(context any) {
	automapper.MapLoose(context, s)
}

func (s *IngestDockerfile) ExecuteV2(stepOutputs any) (any, error) {
	outputs, ok := stepOutputs.(map[string]any)
	if !ok {
		return nil, fmt.Errorf("unexpected stepOutputs type: %T", stepOutputs)
	}

	upload, err := requireUploadOutput(outputs, "UploadDockerfile")
	if err != nil {
		return nil, err
	}

	body := hsacore.IngestDockerfileRequestBody{
		ExecutionId:      s.PipelineExecutionId,
		PipelineId:       s.PipelineId,
		ConnectorRef:     s.ConnectorRef,
		RepoName:         s.RepoName,
		Branch:           s.Branch,
		DockerfilePath:   s.DockerfilePath,
		DockerfileFileId: upload.FileID,
		BaseImages:       []hsacore.IngestBaseImage{},
	}
	if s.RepoUrl != "" {
		body.RepoUrl = &s.RepoUrl
	}
	if s.ContextPath != "" {
		body.ContextPath = &s.ContextPath
	}
	if upload.ContentHash != "" {
		body.ContentHash = &upload.ContentHash
	}
	if md := s.buildMetadata(); md != nil {
		body.Metadata = md
	}

	resp, err := s.HsaClient.IngestDockerfile(context.Background(), body)
	if err != nil {
		return nil, fmt.Errorf("ingest dockerfile: %w", err)
	}

	log.Info().
		Str("dockerfile_id", resp.DockerfileId).
		Bool("created", resp.Created).
		Msg("dockerfile ingested")

	return resp, nil
}

func (s *IngestDockerfile) buildMetadata() *hsacore.IngestMetadata {
	md := hsacore.IngestMetadata{}
	any := false
	if s.CommitId != "" {
		md.CommitId = &s.CommitId
		any = true
	}
	if s.CommitMessage != "" {
		md.CommitMessage = &s.CommitMessage
		any = true
	}
	if s.CommitAuthor != "" {
		md.CommitAuthor = &s.CommitAuthor
		any = true
	}
	if s.PipelineTriggeredBy != "" {
		md.TriggerType = &s.PipelineTriggeredBy
		any = true
	}
	if s.StageId != "" {
		md.StageId = &s.StageId
		any = true
	}
	if s.StepId != "" {
		md.StepId = &s.StepId
		any = true
	}
	if s.BuildNumber != "" {
		md.BuildNumber = &s.BuildNumber
		any = true
	}
	if !any {
		return nil
	}
	return &md
}

func requireUploadOutput(outputs map[string]any, stepName string) (*UploadOutput, error) {
	raw, ok := outputs[stepName]
	if !ok {
		return nil, fmt.Errorf("missing %s output", stepName)
	}
	out, ok := raw.(*UploadOutput)
	if !ok {
		return nil, fmt.Errorf("unexpected %s output type: %T", stepName, raw)
	}
	if out.FileID == "" {
		return nil, fmt.Errorf("%s returned empty fileId", stepName)
	}
	return out, nil
}

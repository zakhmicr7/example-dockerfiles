package steps

import (
	"github.com/peteprogrammer/go-automapper"

	"github.com/harness/hsa-plugins/common/api/hsa"
	"github.com/harness/hsa-plugins/common/api/hsa/hsacore"
	"github.com/harness/hsa-plugins/common/workflow"
)

// UploadDockerfile sends the raw Dockerfile blob to HSA Core and stores the
// returned fileId for IngestDockerfile to reference.
type UploadDockerfile struct {
	DockerfilePath      string
	PipelineId          string
	PipelineExecutionId string
	StepExecutionId     string

	HsaClient *hsa.Client
}

func (s *UploadDockerfile) GetName() string                        { return "UploadDockerfile" }
func (s *UploadDockerfile) CanExecute() bool                       { return true }
func (s *UploadDockerfile) BreakExecutionOnError() bool            { return true }
func (s *UploadDockerfile) GetSubSteps() []workflow.Step           { return nil }
func (s *UploadDockerfile) Execute(previousInput any) (any, error) { return nil, nil }

func (s *UploadDockerfile) Init(context any) {
	automapper.MapLoose(context, s)
}

func (s *UploadDockerfile) ExecuteV2(stepOutputs any) (any, error) {
	return uploadFile(s.HsaClient, s.DockerfilePath, hsacore.Dockerfile,
		s.PipelineId, s.PipelineExecutionId, s.StepExecutionId)
}

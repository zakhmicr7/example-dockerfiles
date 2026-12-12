package steps

import (
	"github.com/peteprogrammer/go-automapper"

	"github.com/harness/hsa-plugins/common/api/hsa"
	"github.com/harness/hsa-plugins/common/api/hsa/hsacore"
	"github.com/harness/hsa-plugins/common/workflow"
)

// UploadSbom sends the SBOM blob to HSA Core and stores the returned fileId
// for IngestArtifactScan to reference per platform.
type UploadSbom struct {
	SbomPath            string
	PipelineId          string
	PipelineExecutionId string
	StepExecutionId     string

	HsaClient *hsa.Client
}

func (s *UploadSbom) GetName() string                        { return "UploadSbom" }
func (s *UploadSbom) CanExecute() bool                       { return s.SbomPath != "" }
func (s *UploadSbom) BreakExecutionOnError() bool            { return true }
func (s *UploadSbom) GetSubSteps() []workflow.Step           { return nil }
func (s *UploadSbom) Execute(previousInput any) (any, error) { return nil, nil }

func (s *UploadSbom) Init(context any) {
	automapper.MapLoose(context, s)
}

func (s *UploadSbom) ExecuteV2(stepOutputs any) (any, error) {
	return uploadFile(s.HsaClient, s.SbomPath, hsacore.Sbom,
		s.PipelineId, s.PipelineExecutionId, s.StepExecutionId)
}

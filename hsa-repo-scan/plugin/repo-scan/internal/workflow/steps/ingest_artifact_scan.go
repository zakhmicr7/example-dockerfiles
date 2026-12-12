package steps

import (
	"context"
	"fmt"

	"github.com/peteprogrammer/go-automapper"
	"github.com/rs/zerolog/log"

	"github.com/harness/hsa-plugins/common/api/hsa"
	"github.com/harness/hsa-plugins/common/api/hsa/hsacore"
	"github.com/harness/hsa-plugins/common/workflow"
	"github.com/harness/hsa-plugins/plugin/repo-scan/internal/workflow/steps/sbom"
)

type IngestArtifactScan struct {
	PipelineExecutionId string
	SbomPath            string

	ImageRegistry   string
	ImageName       string
	ImageTag        string
	ImageDigest     string
	PlatformOs      string
	PlatformArch    string
	PlatformVariant string

	HsaClient *hsa.Client
}

func (s *IngestArtifactScan) GetName() string                        { return "IngestArtifactScan" }
func (s *IngestArtifactScan) CanExecute() bool                       { return s.SbomPath != "" }
func (s *IngestArtifactScan) BreakExecutionOnError() bool            { return true }
func (s *IngestArtifactScan) GetSubSteps() []workflow.Step           { return nil }
func (s *IngestArtifactScan) Execute(previousInput any) (any, error) { return nil, nil }

func (s *IngestArtifactScan) Init(context any) {
	automapper.MapLoose(context, s)
}

func (s *IngestArtifactScan) ExecuteV2(stepOutputs any) (any, error) {
	outputs, ok := stepOutputs.(map[string]any)
	if !ok {
		return nil, fmt.Errorf("unexpected stepOutputs type: %T", stepOutputs)
	}

	sbomUpload, err := requireUploadOutput(outputs, "UploadSbom")
	if err != nil {
		return nil, err
	}
	dockerfile, err := requireDockerfileOutput(outputs)
	if err != nil {
		return nil, err
	}

	packageCount, err := sbom.PackageCount(s.SbomPath)
	if err != nil {
		return nil, err
	}

	body := hsacore.IngestArtifactScanRequestBody{
		ExecutionId:  s.PipelineExecutionId,
		DockerfileId: dockerfile.DockerfileId,
		Image:        s.buildImage(),
		PackageCount: int64(packageCount),
		SbomRefs: []hsacore.IngestSbomRef{{
			PlatformId: s.platformID(),
			SbomFileId: sbomUpload.FileID,
		}},
	}

	resp, err := s.HsaClient.IngestArtifactScan(context.Background(), body)
	if err != nil {
		return nil, fmt.Errorf("ingest artifact scan: %w", err)
	}

	log.Info().
		Str("artifact_id", resp.ArtifactId).
		Int("package_count", packageCount).
		Msg("artifact scan ingested")

	return resp, nil
}

func (s *IngestArtifactScan) buildImage() hsacore.IngestImage {
	img := hsacore.IngestImage{
		Registry: s.ImageRegistry,
		Name:     s.ImageName,
		Tag:      s.ImageTag,
		Digest:   s.ImageDigest,
	}
	platform := hsacore.IngestPlatform{
		Os:           s.PlatformOs,
		Architecture: s.PlatformArch,
	}
	if s.PlatformVariant != "" {
		platform.Variant = &s.PlatformVariant
	}
	img.Platforms = &[]hsacore.IngestPlatform{platform}
	return img
}

func (s *IngestArtifactScan) platformID() string {
	id := s.PlatformOs + "/" + s.PlatformArch
	if s.PlatformVariant != "" {
		id += "/" + s.PlatformVariant
	}
	return id
}

func requireDockerfileOutput(outputs map[string]any) (*hsacore.IngestDockerfileResponse, error) {
	raw, ok := outputs["IngestDockerfile"]
	if !ok {
		return nil, fmt.Errorf("missing IngestDockerfile output")
	}
	out, ok := raw.(*hsacore.IngestDockerfileResponse)
	if !ok {
		return nil, fmt.Errorf("unexpected IngestDockerfile output type: %T", raw)
	}
	if out.DockerfileId == "" {
		return nil, fmt.Errorf("IngestDockerfile returned empty dockerfileId")
	}
	return out, nil
}

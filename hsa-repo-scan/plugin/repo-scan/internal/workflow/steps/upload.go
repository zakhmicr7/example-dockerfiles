package steps

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"os"
	"path/filepath"

	openapi_types "github.com/oapi-codegen/runtime/types"
	"github.com/rs/zerolog/log"

	"github.com/harness/hsa-plugins/common/api/hsa"
	"github.com/harness/hsa-plugins/common/api/hsa/hsacore"
)

// UploadOutput is the shared output of every UploadFile-backed step.
type UploadOutput struct {
	FileID      string
	ContentHash string
}

// uploadFile reads path, calls HSA Core UploadFile with the given fileType,
// and returns the assigned fileId + sha256 of the file content.
func uploadFile(client *hsa.Client, path string, fileType hsacore.UploadFileRequestBodyFileType, pipelineID, executionID, stepExecutionID string) (*UploadOutput, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("read %s: %w", path, err)
	}

	filename := filepath.Base(path)
	var file openapi_types.File
	file.InitFromBytes(data, filename)

	resp, err := client.UploadFile(context.Background(), hsacore.IngestUploadFileMultipartRequestBody{
		PipelineId:      pipelineID,
		ExecutionId:     executionID,
		StepExecutionId: stepExecutionID,
		FileType:        fileType,
		FileName:        &filename,
		File:            file,
	})
	if err != nil {
		return nil, fmt.Errorf("upload %s: %w", fileType, err)
	}

	sum := sha256.Sum256(data)
	hash := "sha256:" + hex.EncodeToString(sum[:])

	log.Info().
		Str("file_id", resp.FileId).
		Str("content_hash", hash).
		Str("file_type", string(fileType)).
		Msg("file uploaded")

	return &UploadOutput{FileID: resp.FileId, ContentHash: hash}, nil
}

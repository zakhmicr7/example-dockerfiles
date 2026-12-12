// Package hsa wraps the generated HSA Core client (common/api/hsa/hsacore)
// with auth, scoping headers, and multipart encoding for file upload.
package hsa

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"mime/multipart"
	"net/http"
	"net/textproto"
	"time"

	"github.com/harness/hsa-plugins/common/api/hsa/hsacore"
)

const defaultTimeout = 30 * time.Second

// Scope is the org/project + account scoping every ingest call needs.
type Scope struct {
	AccountID string
	OrgID     string
	ProjectID string
}

// Client wraps the generated client and adds X-Harness-Token + scope headers.
type Client struct {
	core  *hsacore.ClientWithResponses
	scope Scope
}

func NewClient(endpoint, token string, scope Scope) (*Client, error) {
	httpClient := &http.Client{Timeout: defaultTimeout}

	authEditor := func(_ context.Context, req *http.Request) error {
		req.Header.Set("X-Harness-Token", token)
		return nil
	}

	core, err := hsacore.NewClientWithResponses(
		endpoint,
		hsacore.WithHTTPClient(httpClient),
		hsacore.WithRequestEditorFn(authEditor),
	)
	if err != nil {
		return nil, fmt.Errorf("build hsa core client: %w", err)
	}

	return &Client{core: core, scope: scope}, nil
}

// UploadFile uploads a raw blob and returns the opaque fileId.
// The generated client only emits IngestUploadFileWithBody for multipart, so the
// wrapper handles the multipart encoding from the typed request body.
func (c *Client) UploadFile(ctx context.Context, body hsacore.IngestUploadFileMultipartRequestBody) (*hsacore.UploadFileResponse, error) {
	encoded, contentType, err := encodeUploadFileMultipart(body)
	if err != nil {
		return nil, fmt.Errorf("encode upload body: %w", err)
	}

	resp, err := c.core.IngestUploadFileWithBodyWithResponse(
		ctx,
		c.scope.OrgID, c.scope.ProjectID,
		&hsacore.IngestUploadFileParams{HarnessAccount: c.scope.AccountID},
		contentType, encoded,
	)
	if err != nil {
		return nil, fmt.Errorf("upload file: %w", err)
	}
	if resp.JSON201 != nil {
		return resp.JSON201, nil
	}
	return nil, errorFromUploadFile(resp)
}

func (c *Client) IngestDockerfile(ctx context.Context, body hsacore.IngestDockerfileRequestBody) (*hsacore.IngestDockerfileResponse, error) {
	resp, err := c.core.IngestIngestDockerfileWithResponse(
		ctx,
		c.scope.OrgID, c.scope.ProjectID,
		&hsacore.IngestIngestDockerfileParams{HarnessAccount: c.scope.AccountID},
		body,
	)
	if err != nil {
		return nil, fmt.Errorf("ingest dockerfile: %w", err)
	}
	if resp.JSON201 != nil {
		return resp.JSON201, nil
	}
	return nil, errorFromIngestDockerfile(resp)
}

func (c *Client) IngestArtifactScan(ctx context.Context, body hsacore.IngestArtifactScanRequestBody) (*hsacore.IngestArtifactScanResponse, error) {
	resp, err := c.core.IngestIngestArtifactScanWithResponse(
		ctx,
		c.scope.OrgID, c.scope.ProjectID,
		&hsacore.IngestIngestArtifactScanParams{HarnessAccount: c.scope.AccountID},
		body,
	)
	if err != nil {
		return nil, fmt.Errorf("ingest artifact scan: %w", err)
	}
	if resp.JSON201 != nil {
		return resp.JSON201, nil
	}
	return nil, errorFromIngestArtifactScan(resp)
}

func encodeUploadFileMultipart(body hsacore.IngestUploadFileMultipartRequestBody) (io.Reader, string, error) {
	var buf bytes.Buffer
	mw := multipart.NewWriter(&buf)

	fields := []struct{ key, val string }{
		{"pipelineId", body.PipelineId},
		{"executionId", body.ExecutionId},
		{"stepExecutionId", body.StepExecutionId},
		{"fileType", string(body.FileType)},
	}
	for _, f := range fields {
		if err := mw.WriteField(f.key, f.val); err != nil {
			return nil, "", err
		}
	}
	if body.FileName != nil && *body.FileName != "" {
		if err := mw.WriteField("fileName", *body.FileName); err != nil {
			return nil, "", err
		}
	}

	filename := body.File.Filename()
	if filename == "" {
		filename = "file"
	}
	header := make(textproto.MIMEHeader)
	header.Set("Content-Disposition", fmt.Sprintf(`form-data; name="file"; filename=%q`, filename))
	header.Set("Content-Type", "application/octet-stream")
	part, err := mw.CreatePart(header)
	if err != nil {
		return nil, "", err
	}
	data, err := body.File.Bytes()
	if err != nil {
		return nil, "", fmt.Errorf("read upload file bytes: %w", err)
	}
	if _, err := part.Write(data); err != nil {
		return nil, "", err
	}
	if err := mw.Close(); err != nil {
		return nil, "", err
	}
	return &buf, mw.FormDataContentType(), nil
}

func errorFromUploadFile(r *hsacore.IngestUploadFileResponse) error {
	switch {
	case r.JSON400 != nil:
		return apiError("UploadFile", r.StatusCode(), r.JSON400.Message)
	case r.JSON401 != nil:
		return apiError("UploadFile", r.StatusCode(), r.JSON401.Message)
	case r.JSON404 != nil:
		return apiError("UploadFile", r.StatusCode(), r.JSON404.Message)
	case r.JSON500 != nil:
		return apiError("UploadFile", r.StatusCode(), r.JSON500.Message)
	case r.JSON503 != nil:
		return apiError("UploadFile", r.StatusCode(), r.JSON503.Message)
	}
	return apiError("UploadFile", r.StatusCode(), string(r.Body))
}

func errorFromIngestDockerfile(r *hsacore.IngestIngestDockerfileResponse) error {
	switch {
	case r.JSON400 != nil:
		return apiError("IngestDockerfile", r.StatusCode(), r.JSON400.Message)
	case r.JSON401 != nil:
		return apiError("IngestDockerfile", r.StatusCode(), r.JSON401.Message)
	case r.JSON404 != nil:
		return apiError("IngestDockerfile", r.StatusCode(), r.JSON404.Message)
	case r.JSON500 != nil:
		return apiError("IngestDockerfile", r.StatusCode(), r.JSON500.Message)
	case r.JSON503 != nil:
		return apiError("IngestDockerfile", r.StatusCode(), r.JSON503.Message)
	}
	return apiError("IngestDockerfile", r.StatusCode(), string(r.Body))
}

func errorFromIngestArtifactScan(r *hsacore.IngestIngestArtifactScanResponse) error {
	switch {
	case r.JSON400 != nil:
		return apiError("IngestArtifactScan", r.StatusCode(), r.JSON400.Message)
	case r.JSON401 != nil:
		return apiError("IngestArtifactScan", r.StatusCode(), r.JSON401.Message)
	case r.JSON404 != nil:
		return apiError("IngestArtifactScan", r.StatusCode(), r.JSON404.Message)
	case r.JSON500 != nil:
		return apiError("IngestArtifactScan", r.StatusCode(), r.JSON500.Message)
	case r.JSON503 != nil:
		return apiError("IngestArtifactScan", r.StatusCode(), r.JSON503.Message)
	}
	return apiError("IngestArtifactScan", r.StatusCode(), string(r.Body))
}

func apiError(op string, status int, msg string) error {
	return fmt.Errorf("hsa core %s returned %d: %s", op, status, msg)
}

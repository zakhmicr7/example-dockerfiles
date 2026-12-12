package main

import (
	"strings"

	plugin "github.com/harness/hsa-plugins/plugin/repo-scan"
	"github.com/urfave/cli/v2"
)

func scanFlags() []cli.Flag {
	return []cli.Flag{
		// --- Harness platform context ---
		&cli.StringFlag{
			Name:     "account-id",
			Usage:    "Harness account ID",
			EnvVars:  []string{"HARNESS_ACCOUNT_ID"},
			Required: true,
		},
		&cli.StringFlag{
			Name:     "org-id",
			Usage:    "Harness org ID",
			EnvVars:  []string{"HARNESS_ORG_ID"},
			Required: true,
		},
		&cli.StringFlag{
			Name:     "project-id",
			Usage:    "Harness project ID",
			EnvVars:  []string{"HARNESS_PROJECT_ID"},
			Required: true,
		},
		&cli.StringFlag{
			Name:    "pipeline-id",
			Usage:   "Harness pipeline ID",
			EnvVars: []string{"HARNESS_PIPELINE_ID"},
		},
		&cli.StringFlag{
			Name:    "execution-id",
			Usage:   "Harness pipeline execution ID",
			EnvVars: []string{"HARNESS_EXECUTION_ID"},
		},
		&cli.StringFlag{
			Name:    "stage-id",
			Usage:   "Harness stage ID",
			EnvVars: []string{"HARNESS_STAGE_ID"},
		},
		&cli.StringFlag{
			Name:    "step-id",
			Usage:   "Harness step ID",
			EnvVars: []string{"HARNESS_STEP_ID"},
		},
		&cli.StringFlag{
			Name:    "step-execution-id",
			Usage:   "Harness step execution ID",
			EnvVars: []string{"HARNESS_STEP_UUID"},
		},
		&cli.StringFlag{
			Name:    "pipeline-triggered-by",
			Usage:   "Entity that triggered the pipeline",
			EnvVars: []string{"PIPELINE_TRIGGER_BY"},
		},
		&cli.StringFlag{
			Name:    "build-number",
			Usage:   "Pipeline build number",
			EnvVars: []string{"HARNESS_BUILD_ID", "DRONE_BUILD_NUMBER"},
		},
		&cli.StringFlag{
			Name:    "commit-id",
			Usage:   "Git commit SHA",
			EnvVars: []string{"DRONE_COMMIT_SHA", "GIT_COMMIT"},
		},
		&cli.StringFlag{
			Name:    "commit-message",
			Usage:   "Git commit message",
			EnvVars: []string{"DRONE_COMMIT_MESSAGE"},
		},
		&cli.StringFlag{
			Name:    "commit-author",
			Usage:   "Git commit author",
			EnvVars: []string{"DRONE_COMMIT_AUTHOR_EMAIL", "DRONE_COMMIT_AUTHOR"},
		},

		// --- HSA Core endpoint ---
		&cli.StringFlag{
			Name:     "hsa-endpoint",
			Usage:    "HSA Core service URL",
			EnvVars:  []string{"PLUGIN_HSA_ENDPOINT"},
			Required: true,
		},
		&cli.StringFlag{
			Name:     "hsa-token",
			Usage:    "HSA Core service account token",
			EnvVars:  []string{"PLUGIN_HSA_TOKEN"},
			Required: true,
		},

		// --- Dockerfile ---
		&cli.StringFlag{
			Name:     "dockerfile-path",
			Usage:    "Absolute path to the Dockerfile (e.g. /harness/workspace/Dockerfile)",
			EnvVars:  []string{"PLUGIN_DOCKERFILE_PATH"},
			Required: true,
		},
		&cli.StringFlag{
			Name:    "context-path",
			Usage:   "Docker build context path (default: .)",
			EnvVars: []string{"PLUGIN_CONTEXT_PATH"},
			Value:   ".",
		},

		// --- Source control ---
		&cli.StringFlag{
			Name:     "repo-name",
			Usage:    "Repository name (e.g. org/my-repo)",
			EnvVars:  []string{"CI_REPO"},
			Required: true,
		},
		&cli.StringFlag{
			Name:    "repo-url",
			Usage:   "Full repository URL",
			EnvVars: []string{"CI_REPO_LINK"},
		},
		&cli.StringFlag{
			Name:     "branch",
			Usage:    "Git branch name",
			EnvVars:  []string{"CI_COMMIT_BRANCH"},
			Required: true,
		},
		&cli.StringFlag{
			Name:     "connector-ref",
			Usage:    "Harness connector reference for the source repo",
			EnvVars:  []string{"PLUGIN_CONNECTOR_REF"},
			Required: false,
		},

		// --- SBOM + image identity (single platform) ---
		&cli.StringFlag{
			Name:     "sbom-path",
			Usage:    "Absolute path to the SBOM (SPDX 2.x JSON or syft-json)",
			EnvVars:  []string{"PLUGIN_SBOM_PATH"},
			Required: true,
		},
		&cli.StringFlag{
			Name:     "image-registry",
			Usage:    "Image registry host (e.g. ghcr.io)",
			EnvVars:  []string{"PLUGIN_IMAGE_REGISTRY"},
			Required: true,
		},
		&cli.StringFlag{
			Name:     "image-name",
			Usage:    "Image name (e.g. org/foo)",
			EnvVars:  []string{"PLUGIN_IMAGE_NAME"},
			Required: true,
		},
		&cli.StringFlag{
			Name:     "image-tag",
			Usage:    "Image tag",
			EnvVars:  []string{"PLUGIN_IMAGE_TAG"},
			Required: true,
		},
		&cli.StringFlag{
			Name:     "image-digest",
			Usage:    "Image digest (sha256:...)",
			EnvVars:  []string{"PLUGIN_IMAGE_DIGEST"},
			Required: true,
		},
		&cli.StringFlag{
			Name:    "platform-os",
			Usage:   "Platform OS (default: linux)",
			EnvVars: []string{"PLUGIN_PLATFORM_OS"},
			Value:   "linux",
		},
		&cli.StringFlag{
			Name:    "platform-arch",
			Usage:   "Platform architecture (default: amd64)",
			EnvVars: []string{"PLUGIN_PLATFORM_ARCH"},
			Value:   "amd64",
		},
		&cli.StringFlag{
			Name:    "platform-variant",
			Usage:   "Platform variant (e.g. v8 for arm64/v8)",
			EnvVars: []string{"PLUGIN_PLATFORM_VARIANT"},
		},
	}
}

func runScan(ctx *cli.Context) error {
	hsaEndpoint := strings.TrimSpace(ctx.String("hsa-endpoint"))
	hsaToken := strings.TrimSpace(ctx.String("hsa-token"))

	if hsaEndpoint == "" || hsaToken == "" {
		return cli.Exit("PLUGIN_HSA_ENDPOINT and PLUGIN_HSA_TOKEN are required", 1)
	}

	p := plugin.Plugin{
		AccountId:           ctx.String("account-id"),
		OrgId:               ctx.String("org-id"),
		ProjectId:           ctx.String("project-id"),
		PipelineId:          ctx.String("pipeline-id"),
		PipelineExecutionId: ctx.String("execution-id"),
		StageId:             ctx.String("stage-id"),
		StepId:              ctx.String("step-id"),
		StepExecutionId:     ctx.String("step-execution-id"),
		PipelineTriggeredBy: ctx.String("pipeline-triggered-by"),
		BuildNumber:         ctx.String("build-number"),
		CommitId:            ctx.String("commit-id"),
		CommitMessage:       ctx.String("commit-message"),
		CommitAuthor:        ctx.String("commit-author"),
		HsaEndpoint:         hsaEndpoint,
		HsaToken:            hsaToken,
		DockerfilePath:      ctx.String("dockerfile-path"),
		ContextPath:         ctx.String("context-path"),
		RepoName:            ctx.String("repo-name"),
		RepoUrl:             ctx.String("repo-url"),
		Branch:              ctx.String("branch"),
		ConnectorRef:        ctx.String("connector-ref"),
		SbomPath:            ctx.String("sbom-path"),
		ImageRegistry:       ctx.String("image-registry"),
		ImageName:           ctx.String("image-name"),
		ImageTag:            ctx.String("image-tag"),
		ImageDigest:         ctx.String("image-digest"),
		PlatformOs:          ctx.String("platform-os"),
		PlatformArch:        ctx.String("platform-arch"),
		PlatformVariant:     ctx.String("platform-variant"),
	}

	return p.Scan()
}

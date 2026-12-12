#!/usr/bin/env bash
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
BUILD_PROPERTIES="${PROJECT_ROOT}/build.properties"

read_property() {
    local property_key="$1"
    local default_value="${2:-}"

    if [ -f "$BUILD_PROPERTIES" ]; then
        local value
        value=$(grep "^${property_key}=" "$BUILD_PROPERTIES" | cut -d'=' -f2)
        echo "${value:-$default_value}"
    else
        echo "$default_value"
    fi
}

GO_VERSION=$(read_property "go.version")
BUILD_MAJOR=$(read_property "build.major")
BUILD_MINOR=$(read_property "build.minor")
BUILD_PATCH=$(read_property "build.patch")

if [ -z "$GO_VERSION" ]; then
    echo "Error: go.version not found in build.properties"
    exit 1
fi
if [ -z "$BUILD_MAJOR" ] || [ -z "$BUILD_MINOR" ] || [ -z "$BUILD_PATCH" ]; then
    echo "Error: build version (major/minor/patch) not found in build.properties"
    exit 1
fi

VERSION="${BUILD_MAJOR}.${BUILD_MINOR}.${BUILD_PATCH}"

usage() {
    cat << EOF
Usage: $0 <service> [options]

Services:
  repo-scan    Build HSA Dockerfile Scanner plugin
  all          Build all services

Options:
  -t, --tag TAG                 Image tag (default: ${VERSION})
  -r, --registry REG            Registry prefix (e.g., harness/hsa)
  -g, --go-version VER          Go version (default: ${GO_VERSION})
  -d, --dockerfile NAME         Dockerfile name (default: Dockerfile)
  --target TARGET               Docker build target: builder, debug, prod (default: prod)
  --push                        Push image after build
  --harness-code-harness0-token Token to fetch deps from harness0
  --help                        Show this help message

Environment Variables:
  GO_VERSION    Override Go version from build.properties

Examples:
  $0 repo-scan
  $0 repo-scan --go-version 1.26.3
  $0 repo-scan --tag v0.1.0 --registry harness/hsa --push
  $0 all --tag latest
EOF
}

if [ "$1" = "--help" ] || [ "$1" = "-h" ]; then
    usage
    exit 0
fi

SERVICE="${1:-}"
shift || true

TAG="$VERSION"
REGISTRY=""
TARGET="prod"
PUSH_IMAGE=""
HARNESS_CODE_HARNESS0_TOKEN=""
DOCKERFILE_NAME="Dockerfile"

while [[ $# -gt 0 ]]; do
    case $1 in
        -t|--tag)
            TAG="$2"
            shift 2
            ;;
        -r|--registry)
            REGISTRY="$2"
            shift 2
            ;;
        -g|--go-version)
            GO_VERSION="$2"
            shift 2
            ;;
        -d|--dockerfile)
            DOCKERFILE_NAME="$2"
            shift 2
            ;;
        --target)
            TARGET="$2"
            shift 2
            ;;
        --push)
            PUSH_IMAGE=true
            shift
            ;;
        --harness-code-harness0-token)
            HARNESS_CODE_HARNESS0_TOKEN="$2"
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1"
            usage
            exit 1
            ;;
    esac
done

if [ -z "$SERVICE" ]; then
    echo "Error: Service name required"
    usage
    exit 1
fi

build_service() {
    local service_name="$1"
    local dockerfile_path="${PROJECT_ROOT}/docker/${service_name}/${DOCKERFILE_NAME}"

    if [ ! -f "$dockerfile_path" ]; then
        echo "Error: Dockerfile not found at $dockerfile_path"
        return 1
    fi

    local image_name="${service_name}"
    if [ -n "$REGISTRY" ]; then
        if echo "$REGISTRY" | grep -q '/'; then
            image_name="${REGISTRY}"
        else
            image_name="${REGISTRY}/${service_name}"
        fi
    fi

    echo "=========================================="
    echo "Building: ${service_name}"
    echo "Dockerfile: ${dockerfile_path}"
    echo "Image: ${image_name}:${TAG}"
    echo "Go Version: ${GO_VERSION}"
    echo "Target: ${TARGET}"
    echo "=========================================="

    docker buildx build \
        --platform linux/amd64,linux/arm64 \
        --file "$dockerfile_path" \
        --build-arg GO_VERSION="${GO_VERSION}" \
        --secret id=HARNESS_CODE_HARNESS0_TOKEN,env=HARNESS_CODE_HARNESS0_TOKEN \
        --target "${TARGET}" \
        --tag "${image_name}:${TAG}" \
        ${PUSH_IMAGE:+--push} \
        "${PROJECT_ROOT}"
}

case "$SERVICE" in
    repo-scan)
        build_service "$SERVICE"
        ;;
    all)
        echo "Building all services..."
        for svc in repo-scan; do
            build_service "$svc" || exit 1
        done
        echo ""
        echo "✓ All services built successfully!"
        ;;
    *)
        echo "Error: Unknown service '${SERVICE}'"
        echo "Valid services: repo-scan, all"
        exit 1
        ;;
esac

echo ""
echo "=========================================="
echo "Build Summary"
echo "=========================================="
echo "Dockerfile: ${DOCKERFILE_NAME}"
echo "Go Version: ${GO_VERSION}"
echo "Version Tag: ${TAG}"
echo "Target: ${TARGET}"
echo "=========================================="

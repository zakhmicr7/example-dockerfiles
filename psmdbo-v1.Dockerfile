ARG BASE_IMAGE=ubi10

# Hardened go dev image (shell + apk) replaces golang:1.26
FROM --platform=${BUILDPLATFORM} harness0.harness.io/oci/hhi-images-4x8h6l/go:1.26.12-dev@sha256:ec03fcf88e6469fdb9880fe94915d5db29dc1a86d95207f010896523fe8240c4 AS go_builder
USER root
# GNU find/sed/grep are needed by the license-collecting step (-regextype, -iregex, sed -E); busybox applets lack them
RUN apk add --no-cache findutils sed grep
WORKDIR /go/src/github.com/percona/percona-server-mongodb-operator

COPY psmdbo/go.mod psmdbo/go.sum ./
COPY psmdbo/cmd/mongodb-healthcheck/logger/lumberjack ./cmd/mongodb-healthcheck/logger/lumberjack
RUN go mod download

ARG GIT_COMMIT
ARG GIT_BRANCH
ARG BUILD_TIME
ARG GO_LDFLAGS
ARG GOOS=linux
ARG TARGETARCH
ARG CGO_ENABLED=0

COPY psmdbo/ .

RUN mkdir -p build/_output/bin \
    && GOOS=$GOOS GOARCH=${TARGETARCH} CGO_ENABLED=$CGO_ENABLED GO_LDFLAGS=$GO_LDFLAGS \
       go build -ldflags "-w -s -X main.GitCommit=$GIT_COMMIT -X main.GitBranch=$GIT_BRANCH -X main.BuildTime=$BUILD_TIME" \
           -o build/_output/bin/percona-server-mongodb-operator \
               cmd/manager/main.go \
    && cp -r build/_output/bin/percona-server-mongodb-operator /usr/local/bin/percona-server-mongodb-operator
RUN GOOS=$GOOS GOARCH=${TARGETARCH} CGO_ENABLED=$CGO_ENABLED GO_LDFLAGS=$GO_LDFLAGS \
       go build -ldflags "-w -s -X main.GitCommit=$GIT_COMMIT -X main.GitBranch=$GIT_BRANCH" \
           -o build/_output/bin/mongodb-healthcheck \
               cmd/mongodb-healthcheck/main.go \
    && cp -r build/_output/bin/mongodb-healthcheck /usr/local/bin/mongodb-healthcheck
RUN cp -r $GOPATH/pkg/mod/github.com/hashicorp /lib/

# Looking for all possible License/Notice files and copying them to the image
RUN find $GOPATH/pkg/mod -regextype posix-extended -iregex '.*(license|notice)(\.md|\.txt|$)' \
         -exec \
            sh -c 'mkdir -pv /licenses/$(echo "$0" | sed -E "s/\/(license|notice).*$//gi") \
                   && cp -v "$0" /licenses/$(echo "$0" | sed -E "s/\/(license|notice).*$//gi")' {} \;

# ubi-minimal has no hardened image and ships no language runtime: use busybox (-dev for shell and apk,
# since init-entrypoint.sh is a bash script run in this image).
FROM harness0.harness.io/oci/hhi-images-4x8h6l/busybox:1.38.0-dev@sha256:9d6fbb2013322d1c4644fc300473e0642ef04ed72436a4f51fbdfc969bb0e326 AS ubi
USER root
# Replaces microdnf update; packages replace the ubi-minimal base's tools (bash, coreutils-single, curl, findutils,
# gawk, grep, sed, ca-certificates, libcap, libxml2, glib2, p11-kit-trust, glibc-common).
# Left out: rpm, microdnf, alternatives, libmodulemd (RPM tooling of the old OS).
RUN apk add --no-cache bash coreutils curl findutils gawk grep sed ca-certificates \
        libcap-utils libxml2-utils glib p11-kit p11-kit-trust glibc posix-libc-utils

LABEL name="Percona Server for MongoDB Operator" \
      vendor="Percona" \
      summary="Percona Server for MongoDB Operator simplifies the deployment and management of Percona Server for MongoDB in a Kubernetes or OpenShift environment" \
      description="Percona Server for MongoDB is our free and open-source drop-in replacement for MongoDB Community Edition. It offers all the features and benefits of MongoDB Community Edition, plus additional enterprise-grade functionality." \
      maintainer="Percona Development <info@percona.com>"

COPY --from=go_builder /usr/local/bin/percona-server-mongodb-operator /usr/local/bin/percona-server-mongodb-operator
COPY --from=go_builder /licenses/* /licenses
COPY psmdbo/LICENSE /licenses/
COPY --from=go_builder /usr/local/bin/mongodb-healthcheck /mongodb-healthcheck
# Mozilla licensed source code should be included
COPY  --from=go_builder /lib/hashicorp /lib
COPY psmdbo/build/init-entrypoint.sh /init-entrypoint.sh
COPY psmdbo/build/ps-entry.sh /ps-entry.sh
COPY psmdbo/build/physical-restore-ps-entry.sh /physical-restore-ps-entry.sh
COPY psmdbo/build/pbm-entry.sh /pbm-entry.sh
COPY psmdbo/build/logcollector /logcollector
COPY psmdbo/build/mongot-entrypoint.sh /mongot-entrypoint.sh

USER 2
# original image inherited CMD /bin/bash from ubi-minimal
CMD ["/bin/bash"]

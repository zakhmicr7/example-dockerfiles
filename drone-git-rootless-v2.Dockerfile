# syntax=docker/dockerfile:1
# Stage 1: build drone-git from source against an up-to-date Go toolchain so
# the produced binary embeds the patched stdlib + golang.org/x/crypto.
# Hardened go -dev image (shell, git and apk for the build steps); 1.25.14 is the
# nearest hardened tag at or above the original 1.25.11.
FROM pkg.harness.io/ymqymgu2ndutnzqyzs00ot/hhi-images-mmkbs8/go:1.25.14-dev@sha256:3203a3742b9292c316a8e41ba558c3b0cc6847a46a4772ad98b98e8dc769b7fb AS drone-git-builder
WORKDIR /src
COPY drone-git/go.mod drone-git/go.sum ./
RUN go mod download
COPY drone-git/ .
RUN CGO_ENABLED=0 GOOS=linux GOARCH=amd64 \
    go build -trimpath -ldflags='-s -w' \
        -o /out/drone-git ./

# Stage 2: build git-lfs from source under the same Go toolchain. The
# pre-built upstream tarball ships with go1.25.3 stdlib (drives the critical
# CVE in this image), so we re-vendor it here.
FROM pkg.harness.io/ymqymgu2ndutnzqyzs00ot/hhi-images-mmkbs8/go:1.25.14-dev@sha256:3203a3742b9292c316a8e41ba558c3b0cc6847a46a4772ad98b98e8dc769b7fb AS git-lfs-builder
ARG GIT_LFS_VERSION=v3.7.1
RUN git clone --depth 1 --branch ${GIT_LFS_VERSION} https://github.com/git-lfs/git-lfs.git /src
WORKDIR /src
# Pull patched x/* modules so the built binary doesn't embed stale crypto/net/sys/text (CI-23158).
RUN go get golang.org/x/crypto@v0.52.0 \
           golang.org/x/net@v0.55.0 \
           golang.org/x/sys@v0.45.0 \
           golang.org/x/text@v0.37.0 && \
    go mod tidy
RUN CGO_ENABLED=0 GOOS=linux GOARCH=amd64 \
    go build -trimpath -ldflags='-s -w' \
        -o /out/git-lfs .

# Stage 3: runtime image (originally redhat/ubi10-minimal:10.2).
# Generic OS base with no language runtime: hardened busybox (-dev tag, since
# the build steps need a shell and apk). Runs as root during the build, like the
# original.
FROM pkg.harness.io/ymqymgu2ndutnzqyzs00ot/hhi-images-mmkbs8/busybox:1.38.0-dev@sha256:9d6fbb2013322d1c4644fc300473e0642ef04ed72436a4f51fbdfc969bb0e326
USER root

# microdnf packages replaced with the hardened apk catalogue:
#   shadow-utils -> shadow, tar -> gnutar, openssh -> openssh-client/keygen/keyscan
#   (no sshd was installed originally). GNU tools (coreutils, findutils, grep, sed,
#   gawk, gzip, diffutils) and bash kept because busybox applets lack GNU options.
#   curl kept: shipped by the original image and used by users' pipelines.
#   microdnf update/clean removed (apk --no-cache).
RUN apk add --no-cache \
      ca-certificates \
      unzip \
      git \
      gnutar \
      openssh-client \
      openssh-keygen \
      openssh-keyscan \
      perl \
      shadow \
      findutils \
      bash \
      coreutils \
      curl \
      diffutils \
      gawk \
      grep \
      gzip \
      sed \
      aws-cli-2

# AWS CLI v2 now comes from the hardened catalogue (aws-cli-2) instead of the
# downloaded official installer.

COPY --from=git-lfs-builder /out/git-lfs /usr/local/bin/git-lfs
RUN chmod +x /usr/local/bin/git-lfs

RUN mkdir -p /etc/ssh && chmod -R 777 /etc/ssh

# Remove unnecessary SSL keys
RUN rm -rf /usr/share/doc/perl-IO-Socket-SSL \
          /usr/share/doc/perl-Net-SSLeay/examples/server_key.pem


# The hardened busybox base already has a "busybox" user/group at uid/gid 1000;
# remove it so drone gets the same uid/gid 1000 as in the original image.
RUN (userdel -r busybox || true) && (groupdel busybox 2>/dev/null || true) && \
    groupadd -g 1000 drone && useradd -g drone -s /bin/sh -u 1000 -m drone
# Add enhanced binary with embedded scc and telemetry
# The binary embeds all posix scripts, so we don't need to copy them separately
COPY --from=drone-git-builder /out/drone-git /usr/local/bin/drone-git
RUN chmod +x /usr/local/bin/drone-git

# Create symlink for backward compatibility with old entrypoints
RUN ln -s /usr/local/bin/drone-git /usr/local/bin/clone

USER drone:drone
RUN chmod -R 777 /home/drone

# Use old entrypoint for backward compatibility (now points to enhanced binary)
ENTRYPOINT ["/usr/local/bin/clone"]

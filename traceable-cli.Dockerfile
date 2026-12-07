FROM python:3.12-slim AS newman_builder
WORKDIR /app
RUN apt update
RUN apt install -y build-essential
RUN apt install -y curl
RUN apt install -y libexpat1
RUN apt install -y sqlite3
ENV NODE_VERSION=18
RUN curl -o- https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.1/install.sh | bash
ENV NVM_DIR=/root/.nvm
RUN echo "${NODE_VERSION}" > .nvmrc
RUN . "$NVM_DIR/nvm.sh" && nvm install ${NODE_VERSION}
RUN . "$NVM_DIR/nvm.sh" && nvm use "${NODE_VERSION}"
RUN . "$NVM_DIR/nvm.sh" && nvm alias default ${NODE_VERSION}
RUN . "$NVM_DIR/nvm.sh" && \
    node --version && \
    npm --version && \
    npm install -g newman --save-prod && \
    npm install -g pkg && \
    pkg $(which newman) -t linux
RUN ./newman --help
RUN ls -alh

FROM python:3.12-slim AS base
RUN apt update -y
RUN apt install -y wget apt-transport-https gpg
RUN wget -qO - https://packages.adoptium.net/artifactory/api/gpg/key/public | gpg --dearmor | tee /etc/apt/trusted.gpg.d/adoptium.gpg > /dev/null
RUN echo "deb https://packages.adoptium.net/artifactory/deb $(awk -F= '/^VERSION_CODENAME/{print$2}' /etc/os-release) main" | tee /etc/apt/sources.list.d/adoptium.list
RUN apt update
RUN apt-get install -y \
    temurin-21-jre \
    curl \
    libexpat1 \
    # TODO: Added to fix CVE-2025-69420 OpenSSL vulnerability blocking builds. Remove when base image is updated.
    openssl \
    # TODO: Added to fix CVE-2026-85091 zlib vulnerability. Remove when base image is updated.
    zlib1g \
    # TODO: Upgrade base glibc to 2.41-12+deb13u5. Remove when the base image includes it.
    libc6
RUN python3 -m pip install --upgrade pip

FROM python:3.12-slim AS cli_installer
RUN apt update -y
RUN apt install -y curl net-tools iputils-ping libexpat1
RUN mkdir -p /tmp/dist /tmp/dist_latest
COPY dist_latest/* /tmp/dist_latest
RUN ls -alh /tmp/dist_latest
RUN CLIARCH="CLI$(uname -m)"; echo "Cli Arch: $CLIARCH"; \
  if [ "$CLIARCH" = "CLIx86_64" ]; then \
    cp -v /tmp/dist_latest/traceable-cli-latest-linux-x86_64.tar.gz /tmp/dist; \
  else \
    cp -v /tmp/dist_latest/traceable-cli-latest-linux-aarch64.tar.gz /tmp/dist; \
  fi
RUN ls -alh /tmp/dist/*.tar.gz
COPY scripts/install.sh /tmp/dist/install.sh
RUN chmod +x /tmp/dist/install.sh
RUN /tmp/dist/install.sh --prefix /app --file /tmp/dist/*.tar.gz
RUN rm -rf /tmp/dist/* /tmp/dist_latest/*
COPY entrypoint.sh /entrypoint.sh
COPY ./scripts/liveness_check.py /liveness_check.py

FROM base
VOLUME ["/app/userdata/"]
ENV TRACEABLE_HOME=/app/userdata
ENV PYTHONPATH=/app/userdata
RUN mkdir -p /app/traceable
COPY --from=newman_builder /app/newman /usr/bin/newman
COPY --from=cli_installer /entrypoint.sh /entrypoint.sh
COPY --from=cli_installer /liveness_check.py /liveness_check.py
COPY --from=cli_installer /app/traceable/ /app/traceable
COPY --chmod=0755 ./modules/code-analysis /app/code-analysis
RUN ls -lrt /app/
ENTRYPOINT ["/entrypoint.sh"]

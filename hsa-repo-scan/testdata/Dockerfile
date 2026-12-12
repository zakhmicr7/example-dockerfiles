# Stage 1: builder
FROM python:3.11-slim-bookworm AS builder

RUN apt-get update && apt-get install -y --no-install-recommends \
    gcc \
    libssl-dev && \
    rm -rf /var/lib/apt/lists/*

RUN pip install requests>=2.31.0 Django==4.2.0

# Stage 2: runtime
FROM python:3.11-slim-bookworm

RUN apt-get update && apt-get install -y curl libssl3 && \
    rm -rf /var/lib/apt/lists/*

COPY --from=builder /usr/local/lib/python3.11/site-packages /usr/local/lib/python3.11/site-packages

WORKDIR /app
COPY . .

CMD ["python", "app.py"]

# Test image for the hardening agent: nginx on Debian with apt packages,
# a config written at build time and a curl health check.
FROM nginx:1.27-bookworm

RUN apt-get update \
 && apt-get install -y --no-install-recommends curl ca-certificates gettext-base libpcre2-8-0 \
 && rm -rf /var/lib/apt/lists/*

ENV NGINX_PORT=8080
RUN printf 'server {\n  listen 8080;\n  location / { return 200 "ok\\n"; }\n}\n' > /etc/nginx/conf.d/default.conf

EXPOSE 8080
HEALTHCHECK --interval=30s CMD curl -fs http://localhost:8080/ || exit 1
CMD ["nginx", "-g", "daemon off;"]

# Test image with known CVEs, used to exercise the hardening agent end to end.
# Old, unpatched base and deliberately outdated Python packages. Never deploy it.
FROM python:3.8.10-slim

WORKDIR /app

# Pinned to releases with published CVEs (Flask/Werkzeug, Jinja2, PyYAML, requests, urllib3).
RUN pip install --no-cache-dir \
    flask==1.0.2 \
    werkzeug==0.15.3 \
    jinja2==2.10 \
    pyyaml==5.3 \
    requests==2.19.1 \
    urllib3==1.24.1

COPY app.py .

EXPOSE 8080
CMD ["python", "app.py"]

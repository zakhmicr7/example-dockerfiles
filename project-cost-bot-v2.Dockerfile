FROM python:3.12-slim

WORKDIR /app
COPY project-cost-bot/requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY project-cost-bot/app.py project-cost-bot/report.py ./

RUN useradd -m -u 10001 appuser
USER appuser

ENV PORT=8080 PYTHONUNBUFFERED=1
# One worker so the in-memory cache is shared; threads cover concurrent Slack requests.
CMD exec gunicorn --bind 0.0.0.0:${PORT} --workers 1 --threads 8 --timeout 0 app:app

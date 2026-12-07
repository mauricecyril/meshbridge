# Optional container build. Native install (install.sh) is lighter on a Pi Zero.
#   docker compose up -d --build
# Base image pinned by digest (python:3.12-slim, Dec 2026) so builds are reproducible;
# update the digest deliberately when you want a newer base.
FROM python:3.12-slim@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016
RUN useradd --system --uid 10001 --no-create-home meshbridge
WORKDIR /app
COPY bridge/requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY bridge/meshbridge.py bridge/config.example.toml ./
USER meshbridge
ENTRYPOINT ["python", "-u", "/app/meshbridge.py"]
CMD ["--config", "/config/config.toml"]

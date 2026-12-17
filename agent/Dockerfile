# AIOps agent image (expense-infra-eks v1.5.0). Build from the repo root's agent/ folder:
#   docker build -t joindevops/expense-aiops-agent:1.0.0 agent/
# Runs as UID 10001 with a read-only root filesystem (writable: /data PVC, /tmp emptyDir).
FROM python:3.13-slim AS build
ENV PIP_NO_CACHE_DIR=1 PIP_DISABLE_PIP_VERSION_CHECK=1
WORKDIR /src
COPY pyproject.toml ./
COPY src ./src
RUN python -m venv /opt/venv && /opt/venv/bin/pip install .

FROM python:3.13-slim
ENV PATH=/opt/venv/bin:$PATH PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 HOME=/tmp
COPY --from=build /opt/venv /opt/venv
RUN useradd --uid 10001 --no-create-home --shell /usr/sbin/nologin aiops
USER 10001
EXPOSE 8080
ENTRYPOINT ["python", "-m", "aiops_agent.main"]

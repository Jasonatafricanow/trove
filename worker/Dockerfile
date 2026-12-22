FROM python:3.12-slim

RUN apt-get update \
    && apt-get install -y --no-install-recommends ffmpeg \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --system trove \
    && useradd --system --gid trove --home-dir /app --shell /usr/sbin/nologin trove

WORKDIR /app
COPY --chown=trove:trove worker /app/worker

RUN mkdir -p /data && chown -R trove:trove /data

ENV TROVE_WORKER_HOST=0.0.0.0 \
    TROVE_WORKER_PORT=8790 \
    TROVE_WORKER_DATA_DIR=/data

VOLUME ["/data"]
EXPOSE 8790

USER trove

CMD ["python3", "-m", "worker.server"]

FROM ghcr.io/libops/python:3.14.11-r0-alpine3.24@sha256:92aa5507f320fc2fdd46ccbe3dd97f55179dd7aa987f2bd10fadccd8771c3fce AS python_packages
FROM base

WORKDIR /app

RUN --mount=type=bind,from=python_packages,source=/packages,target=/packages \
    apk add '!python3-ndbm' '!python3-pycache-pyc0' && \
    /packages/python314 && \
    python3 -c 'import bz2, ctypes, dbm.gnu, lzma, readline, sqlite3, ssl, uuid; assert __import__("sys").version_info[:2] == (3, 14)' && \
    create-service-user.sh --name pyapp /app && \
    python3 -m pip install --no-cache-dir --break-system-packages uv && \
    uv --version && cleanup.sh

ENV PIP_BREAK_SYSTEM_PACKAGES=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    FLASK_APP="application.app:app" \
    WORKERS=4 \
    SCRIPT_NAME= \
    PORT=8080

EXPOSE 8080
COPY --link rootfs /
HEALTHCHECK CMD curl -fsS "http://localhost:${PORT}${SCRIPT_NAME%/}/healthcheck"

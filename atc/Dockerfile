FROM python:3.12-slim

RUN groupadd -g 10000 atc \
 && useradd -u 10000 -g 10000 -s /usr/sbin/nologin -M atc \
 && apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates git docker.io \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /app

COPY pyproject.toml README.md ./
COPY src ./src
COPY web ./web

RUN pip install --no-cache-dir .

RUN mkdir -p /etc/atc /var/log/atc \
 && chown -R atc:atc /etc/atc /var/log/atc

USER atc
EXPOSE 8765

CMD ["atc-server"]

# syntax=docker/dockerfile:1
#
# Guile sandbox behind a ttyd browser terminal.
# Build from the repository root:
#   docker build -f web/Dockerfile -t guile-web-sandbox .
#
# Run it with the restrictions in web/compose.yaml; the image alone does
# not stop a container from having network access or capabilities.

ARG BASE=ubuntu:24.04

# Build stage: compile the modules and run the full test suite.  A
# failing escape test fails the image build.
FROM ${BASE} AS build
RUN apt-get update \
 && apt-get install -y --no-install-recommends guile-3.0 guile-3.0-dev make \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY guile-sandbox/ ./
RUN make clean && make && make check && rm -f *.log

# Runtime stage: Guile, ttyd, and an init to reap session processes.
# No compilers, no Guile development files.
FROM ${BASE}
RUN apt-get update \
 && apt-get install -y --no-install-recommends guile-3.0 ttyd tini bubblewrap \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --uid 10001 --user-group --no-create-home \
        --home-dir /nonexistent --shell /usr/sbin/nologin sandy \
 && install -d -o sandy -g sandy -m 0755 /run/ttyd

COPY --from=build /src/bin    /opt/guile-sandbox/bin
COPY --from=build /src/module /opt/guile-sandbox/module
COPY --from=build /src/build  /opt/guile-sandbox/build
COPY web/sandbox-web /usr/local/bin/sandbox-web

USER sandy
WORKDIR /
EXPOSE 7681
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/sandbox-web"]

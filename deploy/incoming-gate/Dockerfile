# incoming-gate — the ONE public intake for webhook deliveries (GitHub, Microsoft Graph): verify, queue
# durably, answer at once, deliver over the private network. Python standard library + the stock Tailscale
# client (userspace). Design: README.md.
#
#   docker build -t incoming-gate:dev deploy/incoming-gate
#
# The registry image is built by CI (.github/workflows/incoming-gate-image.yml), never by hand.

# 🚨 THE PINS, by DIGEST (the index over amd64 + arm64). A bump changes the version AND the digest together,
# and a Tailscale bump is a new LINE (LINE in incoming-gate-image.yml). The client is the one tailnet-bridge pins.
ARG TAILSCALE_IMAGE=tailscale/tailscale:v1.104.4@sha256:ed6480b33c6eb67c9cbd203ed42b9fb57e361986725b6856def71b7a3d9e276c
ARG PYTHON_IMAGE=python:3.13.9-alpine3.22@sha256:e5fa639e49b85986c4481e28faa2564b45aa8021413f31026c3856e5911618b1

FROM ${TAILSCALE_IMAGE} AS tailscale

FROM ${PYTHON_IMAGE} AS gate
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 GATE_CONFIG=/etc/incoming-gate/config.json
COPY --from=tailscale /usr/local/bin/tailscaled /usr/local/bin/tailscale /usr/local/bin/
COPY app /opt/incoming-gate
COPY entrypoint.sh /usr/local/bin/incoming-gate-entrypoint
RUN printf '#!/bin/sh\nexec python3 /opt/incoming-gate/cli.py "$@"\n' > /usr/local/bin/incoming-gate \
 && chmod 0755 /usr/local/bin/incoming-gate /usr/local/bin/incoming-gate-entrypoint \
 && chmod -R a+rX /opt/incoming-gate
USER 65532:65532
EXPOSE 8080 8081
ENTRYPOINT ["/usr/local/bin/incoming-gate-entrypoint"]

# ── The test stage: the SHIPPED code, before anything is published. A failing test fails the build. ────────
FROM gate AS test
USER root
COPY test /test
RUN chmod -R a+rX /test
USER 65532:65532
RUN tailscale version >/dev/null && tailscaled --version >/dev/null \
 && cd /tmp && PYTHONPATH=/opt/incoming-gate python3 -m unittest discover -s /test -p 'test_*.py' -v \
 && python3 /test/smoke.py /opt/incoming-gate \
 && echo ok > /tmp/tests-passed

# ── The image that ships: the gate stage, plus a proof the tests ran ───────────────────────────────────────
FROM gate
COPY --from=test /tmp/tests-passed /etc/incoming-gate-tests-passed

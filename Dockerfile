# =============================================================================
# Hermes Suite — All-in-One Container Image
# Combines: hermes-agent + hermes-webui + hermes-dashboard
#
# Solves Podman v3.4.4 UID/GID sharing limitation between multiple containers
# by running all three services in a single container under one user.
#
# Services:
#   hermes-gateway   — Agent gateway on port 8642 (CLI, Telegram, cron, tools)
#   hermes-dashboard — Built-in monitoring dashboard on port 9119
#   hermes-webui     — Browser chat interface on port 8787
#
# Build:  podman build -t hermes-suite:0.23.6-0.52.763 .
# Run:    podman-compose up -d
# =============================================================================

# ---------------------------------------------------------------------------
# Stage 1: Use the official hermes-agent image as the base
# This already contains the agent code, the built-in web dashboard (hermes
# dashboard), the gateway, s6-overlay, and a tool store under
# /opt/hermes/tools (Python 3.14, Node.js, npm, Playwright Chromium, uv,
# ripgrep, ffmpeg). Only some of those tools are symlinked onto PATH; Stage 4
# covers the ones that are not.
# ---------------------------------------------------------------------------
ARG AGENT_VERSION=v0.23.6
ARG ENABLE_WHATSAPP_BRIDGE=false

FROM docker.io/nousresearch/hermes-agent:${AGENT_VERSION}

USER root

# ---------------------------------------------------------------------------
# Stage 2: Install system dependencies needed by all services
# ---------------------------------------------------------------------------
RUN apt-get update && apt-get install -y --no-install-recommends \
        sudo \
        git \
        curl \
        nano \
        net-tools \
        iputils-ping \
        iproute2 \
        openssh-client \
        procps \
        build-essential \
    && rm -rf /var/lib/apt/lists/*

# Allow hermes user to use sudo without password
RUN echo "hermes ALL=(ALL) NOPASSWD:ALL" >> /etc/sudoers

# ---------------------------------------------------------------------------
# Stage 3: Browser payload for the agent
# The base stages the pinned browser; this stage only decides whether to keep
# it. Skipped entirely when INSTALL_BROWSER=false (ENABLE_BROWSER=false in
# versions.env, or ./build.sh --no-browser). The base ships its Chromium
# inside the tool store as /opt/hermes/tools/chromium-<rev> (chromium-1254 at
# agent v0.23.6; the resolved binary is chrome-linux64/chrome, recorded in
# /etc/hermes/chromium-executable-path). The directory name is build-numbered,
# so the slim branch strips it with a glob — a literal path would stop matching
# at the next Chromium revision and leave the base's ~600MB full Chrome inside a
# "slim" image. The full variant keeps that browser: at this agent the base's pm
# stages it and the agent resolves it from the record, so no Playwright install
# happens here (see the ARG block below).
# WhatsApp bridge is removed by default (ENABLE_WHATSAPP_BRIDGE=false).
# Set --build-arg ENABLE_WHATSAPP_BRIDGE=true or use --whatsapp flag in
# build.sh to include it.
# ---------------------------------------------------------------------------
# NOTE: both ARGs must be re-declared inside this build stage. ARGs declared
# before FROM are global-scope (FROM lines only); without an in-stage
# declaration they expand to an empty string in RUN commands, which silently
# disables the toggles (that is how the --whatsapp flag used to be a no-op).
ARG INSTALL_BROWSER=true
ARG ENABLE_WHATSAPP_BRIDGE=false
# Browser payload at agent v0.23.6: the base's pm stages pinned full Chromium
# into /opt/hermes/tools at build time and bakes the resolved binary path into
# /etc/hermes/chromium-executable-path, which hermes_cli/browser_runtime.py
# reads. Upstream's own Dockerfile states "no separate Playwright install", and
# the repo's preinstall guard now rejects a bare `npm install` in /opt/hermes
# because it demands its pinned pnpm. The v0.22.5 recipe (npm install plus
# `playwright install --with-deps chromium --only-shell`) therefore no longer
# applies: the full variant keeps the base's browser, and only the slim variant
# strips it. That old recipe also apt-installed Chromium's shared libraries as a
# side effect; the base declares them itself now, so dropping it loses none
# (verified: the baked binary reports its version inside this base).
RUN if [ "$INSTALL_BROWSER" != "true" ]; then \
        rm -rf /opt/hermes/.playwright /opt/hermes/tools/chromium* /opt/hermes/tools/ffmpeg-*; \
    fi && \
    if [ "$ENABLE_WHATSAPP_BRIDGE" != "true" ]; then rm -rf /opt/hermes/scripts/whatsapp-bridge; fi && \
    rm -rf /var/lib/apt/lists/*

# ---------------------------------------------------------------------------
# Stage 4: Install supervisord via uv (not available in Debian Trixie apt)
# We install it into a dedicated venv at /opt/supervisor.
# Agent v0.23.6 still ships uv OFF-PATH, under
# /opt/hermes/tools/uv-<ver>-<arch>/ (uv-0.13.5-linux-<arch> at this tag);
# /usr/local/bin symlinks only node, npm, npx, ffmpeg, rg and python3.
# Symlink uv in so Stages 4-5 can call it bare on every arch; the glob fails
# the build loudly if upstream moves it again.
# --python /usr/bin/python3 (system 3.13.5 at v0.23.6) for the SUPERVISOR
# venv. Two reasons:
# 1) The agent base ships /opt/hermes/.python-version ("3.14"), which makes a
#    bare 'uv venv' provision a managed CPython under /root/.local (mode 700);
#    the runtime user cannot execute that ("bad interpreter: Permission
#    denied"). Passing --python explicitly takes the file out of the decision.
# 2) The 3.14-conditional pair is still unsatisfiable at v0.23.6. Resolving
#    'uv pip install -e /opt/hermes[all,...,fal,documents]' on 3.14.9 fails:
#    "browser-harness>=0.1.13 depends on pillow==12.3.0 and hermes-agent
#    depends on browser-harness==0.1.13 ... incompatible" with hermes-agent's
#    pillow==13.0.0 (measured in the v0.23.6 image build, 2026-11-19). On
#    3.13.5 the browser-harness marker does not apply and the same extras
#    list resolves. NOTE: 'uv pip install --dry-run' reported this same
#    combination as resolvable on 3.14.9 — only the real install rejects it,
#    so dry-run must not be the deciding probe here.
#    The webui venv does NOT re-resolve the extras (Stage 5): it reuses the
#    base image's already-solved pin set, on the base's own interpreter.
# 3.13.5 is inside the agent's requires-python (>=3.11,<3.15).
# ---------------------------------------------------------------------------
RUN ln -sf /opt/hermes/tools/uv-*/uv /usr/local/bin/uv && \
    uv --version
RUN uv venv --python /usr/bin/python3 /opt/supervisor && \
    uv pip install --python /opt/supervisor/bin/python3 supervisor && \
    ln -sf /opt/supervisor/bin/supervisord /usr/local/bin/supervisord && \
    ln -sf /opt/supervisor/bin/supervisorctl /usr/local/bin/supervisorctl

RUN mkdir -p /var/log/supervisor /var/run/supervisor && \
    chown -R hermes:hermes /var/log/supervisor /var/run/supervisor

# ---------------------------------------------------------------------------
# Stage 5: Install hermes-webui
# The webui is a Python web server (server.py). We clone it from GitHub
# and set up its own venv using uv (avoids python3-venv package requirement).
# The webui needs the agent's Python deps to import agent modules.
#
# INTERPRETER: the venv runs on the base image's agent interpreter
# (/usr/local/bin/python3, 3.14.9 at v0.23.6), NOT the system 3.13.5.
# At v0.23.6 every one of the agent's 50 core dependencies in pyproject.toml
# carries the marker "; python_version >= '3.14'". A 3.13 venv therefore
# installs NONE of them: no python-dotenv, openai, rich, jinja2, psutil,
# packaging, prompt_toolkit, tqdm, ... The editable install still "succeeds"
# (the optional extras are not marker-gated), the image boots, and every
# session then dies with "AIAgent not available -- check that hermes-agent
# is on sys.path" (run_agent.py -> hermes_cli.env_loader -> import dotenv).
# Observed on the 0.23.6-0.52.763 build: 32 package names present in the
# previous production image were missing from the webui venv.
#
# PINS: we do not re-resolve the extras list here. Resolving
# '-e /opt/hermes[all,...,fal,documents]' on 3.14.9 fails outright
# (browser-harness wants pillow==12.3.0 vs the agent's pillow==13.0.0, see
# Stage 4 note 2). Instead the venv is seeded with the base image's own
# already-solved set, read straight from /opt/hermes/.venv, then linked to
# the agent source with --no-deps. Same packages, same versions, same
# interpreter as the agent the gateway runs on, so the in-process agent and
# the gateway can never drift. hindsight is no longer an image extra
# upstream — it is a catalog plugin whose deps lazy-install at plugin-install
# time into the durable /opt/data volume (#38128).
#
# PIN to a specific tag for reproducible builds — never use 'master'.
# ---------------------------------------------------------------------------
ARG HERMES_WEBUI_VERSION=v0.52.763
RUN cd /opt && \
    git clone --depth 1 --branch ${HERMES_WEBUI_VERSION} \
        https://github.com/nesquena/hermes-webui.git hermes-webui && \
    uv venv --python /usr/local/bin/python3 /opt/hermes-webui/venv && \
    uv pip freeze --python /opt/hermes/.venv/bin/python3 > /tmp/agent-pins.txt && \
    test "$(grep -c '==' /tmp/agent-pins.txt)" -ge 100 || \
        { echo "ERROR: base agent venv freeze is implausibly small"; exit 1; } && \
    uv pip install --python /opt/hermes-webui/venv/bin/python3 --no-cache-dir \
        --no-deps -r /tmp/agent-pins.txt && \
    uv pip install --python /opt/hermes-webui/venv/bin/python3 --no-cache-dir -r /opt/hermes-webui/requirements.txt && \
    uv pip install --python /opt/hermes-webui/venv/bin/python3 --no-cache-dir --no-deps -e /opt/hermes && \
    rm -rf /opt/hermes-webui/.git /tmp/agent-pins.txt && \
    cd /opt/hermes-webui && \
    /opt/hermes-webui/venv/bin/python -c \
        "from run_agent import AIAgent; print('AIAgent:', AIAgent.__module__)" && \
    /opt/hermes-webui/venv/bin/python -c "import api.streaming" && \
    echo "webui venv imports the agent: ok"

# Bake version tag into the webui
RUN echo "__version__ = '${HERMES_WEBUI_VERSION}'" > /opt/hermes-webui/api/_version.py

# ---------------------------------------------------------------------------
# Patch (upstream webui #7048): named profiles don't inherit root .env vars.
# Mirrors the allowlist design from upstream PR #7060 (maintainer-reviewed
# revision): only non-secret operator/runtime settings may fall back to the
# root $HERMES_HOME/.env; profile-defined keys always win; secrets and
# HERMES_WEBUI_* server keys are never inherited. Default profile is
# unaffected (it reads the root .env as its own layer). DROP THIS PATCH when
# a stable webui tag ships _ROOT_ENV_SHARE_ALLOWLIST in api/profiles.py.
#
# NOTE: the patch is a COPY+RUN of patches/webui-root-env-7048.py, not a
# Dockerfile heredoc — podman 3.4.x (Jetson Nano / JetPack 4 era) predates
# heredoc support and would parse the patch body as Dockerfile instructions.
COPY patches/webui-root-env-7048.py /tmp/webui-root-env-7048.py
RUN python3 /tmp/webui-root-env-7048.py && rm /tmp/webui-root-env-7048.py

# ---------------------------------------------------------------------------
# Patch: suite-release update check. When HERMES_SUITE_RELEASE_TAG is baked
# (suite builds), the webui update banner reports hermes-suite releases
# (github.com/sunnysktsang/hermes-suite) and the matching
# ascensionoid/hermes-suite image tag instead of upstream webui releases and
# ghcr.io/nesquena/hermes-webui (which a suite deployment cannot use).
# Empty tag (non-suite builds of the webui alone) leaves upstream behavior
# unchanged. DROP THIS PATCH when upstream webui ships a deployment-aware
# release check natively.
# NOTE: ARGs are declared in-stage (after FROM) so they expand in RUN/ENV;
# global-scope ARGs before FROM do not (see the INSTALL_BROWSER note above).
ARG HERMES_SUITE_RELEASE_TAG=""
ARG HERMES_SUITE_IMAGE_REF=""
ENV HERMES_SUITE_RELEASE_TAG=${HERMES_SUITE_RELEASE_TAG}
ENV HERMES_SUITE_IMAGE_REF=${HERMES_SUITE_IMAGE_REF}
COPY patches/webui-suite-release-check.py /tmp/webui-suite-release-check.py
RUN python3 /tmp/webui-suite-release-check.py && rm /tmp/webui-suite-release-check.py

# Ensure venv is owned by hermes so runtime lazy-dep auto-install works (#6).
RUN chown -R hermes:hermes /opt/hermes-webui/venv

# ---------------------------------------------------------------------------
# Stage 6: Set up supervisord config and startup script
# ---------------------------------------------------------------------------
COPY supervisord.conf /etc/supervisor/supervisord.conf
COPY start.sh /opt/hermes-suite/start.sh
RUN chmod +x /opt/hermes-suite/start.sh

# ---------------------------------------------------------------------------
# Patch: disable dashboard auto-sso — the upstream middleware auto-redirects
# to /auth/login (OAuth start) when a single provider is registered, but
# BasicAuthProvider is password-only and raises NotImplementedError there.
# Skip it so unauthenticated requests go directly to /login (password form).
# ---------------------------------------------------------------------------
RUN sed -i 's/auto = _auto_sso_response(request)/auto = None  # disabled: BasicAuthProvider has no OAuth start flow/'     /opt/hermes/hermes_cli/dashboard_auth/middleware.py

# ---------------------------------------------------------------------------
# Stage 7: Environment, labels, and runtime config
# ---------------------------------------------------------------------------
# Re-declare ARGs after FROM so they are available in LABEL
ARG AGENT_VERSION=v0.23.6
ARG ENABLE_WHATSAPP_BRIDGE=false
ARG HERMES_WEBUI_VERSION=v0.52.763

LABEL org.opencontainers.image.title="Hermes Suite" \
      org.opencontainers.image.description="All-in-one: hermes-agent + hermes-webui + hermes-dashboard" \
      org.opencontainers.image.source="https://github.com/sunnysktsang/hermes-suite" \
      org.opencontainers.image.vendor="sunnysktsang" \
      hermes-suite.agent-version="${AGENT_VERSION}" \
      hermes-suite.webui-version="${HERMES_WEBUI_VERSION}"

ENV PATH="/opt/hermes/.venv/bin:/opt/hermes-webui/venv/bin:$PATH"
ENV HERMES_HOME=/opt/data
ENV HERMES_DATA_DIR=/opt/data
ENV PLAYWRIGHT_BROWSERS_PATH=/opt/hermes/tools

# hermes-agent web dist (built into the base image)
ENV HERMES_WEB_DIST=/opt/hermes/hermes_cli/web_dist

# hermes-webui settings
ENV HERMES_WEBUI_HOST=0.0.0.0
ENV HERMES_WEBUI_PORT=8787
ENV HERMES_WEBUI_STATE_DIR=/opt/data/webui
ENV HERMES_WEBUI_DEFAULT_WORKSPACE=/workspace
ENV HERMES_WEBUI_AGENT_DIR=/opt/hermes

# Expose all service ports
EXPOSE 8642 8787 9119

# Workspace directory
RUN mkdir -p /workspace

WORKDIR /opt/hermes

# Entrypoint: run start.sh which sets up config then launches supervisord
ENTRYPOINT ["/opt/hermes-suite/start.sh"]
CMD ["supervisord", "-c", "/etc/supervisor/supervisord.conf", "-n"]

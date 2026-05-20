# Firefox DevTools MCP — container image
#
# Two-stage build:
#   builder  — compiles the TypeScript source (not needed if we pull from npm,
#              but we build from the git checkout for reproducibility)
#   runtime  — Node 22 + Firefox ESR + supergateway HTTP/SSE bridge
#
# supergateway (https://github.com/supercorp-ai/supergateway) is a single-binary
# stdio-to-SSE/HTTP bridge.  It wraps any stdio MCP server and exposes:
#   GET  /sse        — MCP SSE transport  (legacy clients)
#   POST /message    — MCP SSE transport  (legacy clients)
#   POST /mcp        — MCP Streamable-HTTP transport (SDK >=1.x clients)
# See transport-choice note in firefox-mcp-README.md.
#
# ENV knobs (all optional):
#   FIREFOX_HEADLESS      true|false (default true)
#   GATEWAY_PORT          port supergateway listens on (default 3000)
#   MCP_EXTRA_ARGS        extra args forwarded to firefox-devtools-mcp

# ── stage 1: build ───────────────────────────────────────────────────────────
FROM node:22-bookworm AS builder

RUN apt-get update && \
    apt-get install -y --no-install-recommends python3 make g++ && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /build
COPY package*.json ./
RUN npm ci

COPY . .
RUN npm run build

# ── stage 2: runtime ─────────────────────────────────────────────────────────
FROM node:22-bookworm-slim

# Firefox ESR (Debian bookworm ships 115 ESR; ≥100 is required)
RUN apt-get update && \
    apt-get install -y --no-install-recommends \
        firefox-esr \
        # geckodriver needs libdbus-glib; also required by Firefox in headless mode
        libdbus-glib-1-2 \
        # needed for Xvfb-less headless (MOZ_HEADLESS path)
        libgtk-3-0 \
        libx11-xcb1 \
        libxt6 \
        # ca-certs for npm installs / TLS
        ca-certificates && \
    rm -rf /var/lib/apt/lists/*

# Install supergateway globally (pinned for reproducibility)
# supergateway wraps any stdio MCP server and exposes SSE + Streamable-HTTP.
RUN npm install -g supergateway@0.10.5 && npm cache clean --force

WORKDIR /app

# Production deps only (no devDependencies)
COPY package*.json ./
RUN npm ci --omit=dev && npm cache clean --force

# Built artefacts from stage 1
COPY --from=builder /build/dist ./dist

# Non-root user (mirrors upstream Dockerfile)
RUN groupadd -g 1001 -r nodejs && \
    useradd -r -g nodejs -u 1001 -m -d /home/nodejs nodejs && \
    chown -R nodejs:nodejs /app /home/nodejs

USER nodejs

ENV NODE_ENV=production \
    FIREFOX_HEADLESS=true \
    # supergateway listens here; matched by the k8s Service
    GATEWAY_PORT=3000 \
    MCP_EXTRA_ARGS=""

EXPOSE 3000

# supergateway forwards stdin/stdout to the MCP server process.
# The --stdio flag tells it the server speaks stdio; it auto-selects
# both SSE (/sse + /message) and Streamable-HTTP (/mcp) endpoints.
CMD ["sh", "-c", \
     "exec supergateway \
        --stdio \"node /app/dist/index.js --headless $MCP_EXTRA_ARGS\" \
        --port $GATEWAY_PORT"]

# Firefox DevTools MCP pool

Headless Firefox exposed as an in-cluster MCP server, using
[firefox-devtools-mcp](https://github.com/mozilla/firefox-devtools-mcp) (Mozilla)
wrapped with [supergateway](https://github.com/supercorp-ai/supergateway) for
HTTP/SSE transport.

---

## Architecture

```
Claude Code / Cursor / Cline
        │  HTTP  POST /mcp  (Streamable-HTTP)
        ▼
 firefox-devtools-pool:3000   ← k8s Service (ClusterIP)
        │
   [ supergateway ]           ← stdio→HTTP bridge (no code changes to MCP server)
        │  stdin/stdout
   [ firefox-devtools-mcp ]   ← Node 22 MCP server
        │  WebDriver BiDi / geckodriver
   [ Firefox ESR (headless) ] ← launched per-session, no display needed
```

### MCP transport choice — why supergateway?

`firefox-devtools-mcp` (as of v0.9.3) only supports **stdio** transport.
It uses `StdioServerTransport` from `@modelcontextprotocol/sdk` and has no
`--port` flag.

Two wrapping approaches were considered:

| Option | Pros | Cons |
|---|---|---|
| **supergateway** (chosen) | Zero source changes; single `npm install -g` step; exposes both SSE and Streamable-HTTP; actively maintained | Extra process in the pod |
| Patch `index.ts` to add `StreamableHttpServerTransport` | No extra process | Requires forking/patching upstream; drift risk |

supergateway is the simplest, zero-drift path.  It exposes:
- `GET /sse` + `POST /message` — legacy SSE transport (Claude Desktop, older Cline)
- `POST /mcp` — Streamable-HTTP transport (MCP SDK ≥1.x, Claude Code, Cursor)

---

## Apply

```bash
# 1. Build and push the image (see "Image build" below)
# 2. Apply all manifests:
kubectl apply -f k8s/deployment.yaml
kubectl apply -f k8s/service.yaml

# Verify
kubectl -n browser-harness get pods,svc -l app.kubernetes.io/name=firefox-devtools-pool
```

In the forgejo-experiments GitOps repo, an ArgoCD Application at
`argocd/applications/firefox-mcp.yaml` syncs `k8s/` from this repo.

---

## Image build

No image is pre-published to Docker Hub.  Build from source:

```bash
# Requires: Docker with buildx, registry credentials
REGISTRY=forgejo.atchison.io ORG=aatchison ./build.sh
```

Then update `k8s/deployment.yaml` → `image:` with the pushed reference.
(Or just push to main; the Forgejo Actions workflow does this for you.)

The Dockerfile is a two-stage build:
- **builder**: compiles the TypeScript with `npm run build`
- **runtime**: Node 22 slim + Firefox ESR + supergateway (globally installed)

---

## Connect from Claude Code / Cursor / Cline

### In-cluster (e.g. from a runner pod)

**Streamable-HTTP (preferred)**:
```bash
claude mcp add firefox-devtools \
  --transport http \
  http://firefox-devtools-pool.browser-harness.svc:3000/mcp
```

**SSE (legacy)**:
```bash
claude mcp add firefox-devtools \
  --transport sse \
  http://firefox-devtools-pool.browser-harness.svc:3000/sse
```

### From your laptop (port-forward)

```bash
kubectl port-forward -n browser-harness svc/firefox-devtools-pool 3000:3000
# then in another terminal:
claude mcp add firefox-devtools --transport http http://localhost:3000/mcp
```

### Cursor / Cline `mcp.json`

```json
{
  "mcpServers": {
    "firefox-devtools": {
      "url": "http://firefox-devtools-pool.browser-harness.svc:3000/mcp",
      "transport": "http"
    }
  }
}
```

---

## Quick path test (liveness probe)

```bash
# Verify the HTTP gateway is up (returns supergateway root page or 404):
kubectl run ffmcp-probe --rm -it --restart=Never \
  --image=curlimages/curl:latest -n browser-harness -- \
  curl -sf http://firefox-devtools-pool.browser-harness.svc:3000/mcp \
    -H "Content-Type: application/json" \
    -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"probe","version":"0"}}}'
```

Expected: a JSON-RPC response with `"result": {"protocolVersion": ...}` — confirms
the MCP server is alive and Firefox has started.

---

## Comparison: Firefox MCP pool vs. Chromium browser-pool

| | Chromium `browser-pool` | Firefox `firefox-devtools-pool` |
|---|---|---|
| **Image** | `chromedp/headless-shell` | Custom (Node 22 + Firefox ESR + supergateway) |
| **Protocol** | CDP (WebSocket) | WebDriver BiDi + MCP over HTTP/SSE |
| **Client interface** | Raw CDP / browser-harness CLI | MCP tools (navigate, click, screenshot, console, network, …) |
| **Session model** | Many clients share one Chrome per pod | One Firefox per pod-session (owned by MCP server) |
| **Memory per pod** | ~512 Mi req / 2 Gi limit | ~700 Mi req / 3 Gi limit |
| **Persistent profiles** | Ephemeral (StatefulSet + PVC for persistence) | Ephemeral (set `MCP_EXTRA_ARGS=--profile-path /data/ff-profile` + PVC) |
| **Transport** | WebSocket CDP | MCP Streamable-HTTP / SSE |
| **Best for** | browser-harness CLI agents, low-level CDP | Claude Code / Cursor / Cline via MCP tools |

---

## What is NOT supported

- **Parallel isolated sessions per replica**: each pod runs one Firefox instance
  shared by whichever MCP client connects.  For true isolation, scale replicas
  and use a headless Service + per-pod DNS to route each client to its own pod.
  (TODO: StatefulSet + headless Service pattern, same as the chromium pool note.)
- **Persistent browser profiles across pod restarts**: Firefox writes its profile
  to `/tmp` inside the pod.  Add a PVC and set `MCP_EXTRA_ARGS=--profile-path
  /data/ff-profile` to persist cookies/login state.
- **Proxy support**: no managed proxy.  For egress proxying, inject an HTTP_PROXY
  env var or add a squid sidecar.
- **liveUrl watch-along**: no VNC/noVNC sidecar.  Add one if you need to observe
  the browser visually.
- **Captcha / stealth hardening**: Firefox in headless mode is more detectable
  than a patched Chromium.  Firefox-specific stealth extensions (e.g.
  `uBlock Origin`) can be installed via `--firefox-arg` but are not configured
  by default.

---

## Secret management

`firefox-devtools-mcp` requires no secrets for basic browser control.  If you
add authenticated proxy support or extension APIs that need tokens, follow the
same placeholder pattern as `forgejo/secret.placeholder.yaml`:

```yaml
# k8s/secret.placeholder.yaml  (DO NOT COMMIT real values)
apiVersion: v1
kind: Secret
metadata:
  name: firefox-mcp-config
  namespace: browser-harness
type: Opaque
stringData:
  proxy-url: REPLACE_ME   # e.g. http://user:pass@squid.internal:3128
```

Then mount it as an env var in the Deployment:
```yaml
env:
  - name: HTTP_PROXY
    valueFrom:
      secretKeyRef:
        name: firefox-mcp-config
        key: proxy-url
```

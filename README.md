# Dell AI Demo

A local, customer-facing demo environment for Dell AI hardware (**Pro Max GB10**, RTX 4070 and Blackwell 4000 nodes). One
window, zero terminal: pre-built AI demos plus live silicon telemetry, so an
audience can watch the GPU, memory, and power respond to real AI
workloads in real time.

Everything runs on your own hardware — no cloud, no internet needed during a demo.

Image Studio and Runbooks are optional. Set `INSTALL_IMAGEGEN=1` to add SDXL
dependencies, and `DOWNLOAD_IMAGEGEN=1` to cache its model weights at startup
(`HF_HOME` defaults to the persistent `./data/huggingface` directory). The
dashboard needs NVIDIA GPU access for image generation; use
`compose.ui.gpu.yml` as an override when deploying with Docker Compose
(`docker compose -f compose.ui.yml -f compose.ui.gpu.yml up -d --build`).
Set `INSTALL_RUNBOOKS=1` to include NVIDIA's DGX Spark playbooks in the image.

## Deploy

One image (based on `vllm/vllm-openai:latest`) runs as a vLLM compute node (`compose.vllm.yml`)
or dashboard (`compose.ui.yml`), paired with `compose.agent.yml` for telemetry (`:9101`). Discrete
x86 GPUs can also run `compose.llamacpp.yml` for MoE models split across VRAM and system RAM. Pick the profile that matches
each compute machine — it sets the model roles and vLLM engine settings:

| Machine | Profile |
|---|---|
| GB10 (arm64) | `gb10` (default) |
| Debian + 12GB RTX 4070 | `rtx4070` |
| Windows + 16GB Blackwell 4000 | `blackwell4000` |
| Windows + Intel Core Ultra 7 265HX (NPU) | `ultra7-265hx` |
| Windows + Intel Core Ultra 5 335 (NPU) | `ultra5-335` |

Requirements: Docker plus the NVIDIA Container Toolkit (Linux), or Docker Desktop with WSL2 GPU
support (Windows). On the GB10, `scripts/deploy-compute.sh <profile>` and `scripts/deploy-ui.sh` build and restart the stacks without Dockhand.
Set `VLLM_MODEL` to override the profile's HuggingFace model ID (and `HF_TOKEN` for gated models). Models
persist in the `huggingface` volume; the dashboard's state is in `./data`.

To update, redeploy the stack in Dockhand (it pulls the latest commit and rebuilds), or on the
GB10 run `PULL_GIT=1 scripts/deploy-compute.sh <profile>`.

### Split deployment: compute nodes + one dashboard

With Dockhand: add each machine's stack from this Git repo (`compose.vllm.yml` or `compose.llamacpp.yml`
plus `compose.agent.yml` on GPU boxes, `compose.ui.yml` for the dashboard), enable build at deploy, and set the variables below in the
stack environment. Redeploying pulls the latest commit and rebuilds.

Run `compose.vllm.yml` (or `compose.llamacpp.yml`) + `compose.agent.yml` on each GPU machine and
`compose.ui.yml` anywhere on the tailnet (no GPU needed):

```bash
# on each GPU machine — vLLM option:
DEMO_PROFILE=blackwell4000 docker compose -f compose.vllm.yml up -d --build
# OR llama.cpp MoE option (attention + KV in VRAM, MoE experts in RAM):
docker compose -f compose.llamacpp.yml --env-file env/blackwell4000-llamacpp.env up -d
# standalone metrics agent (:9101) on each compute machine:
DEVICE_NAME="Blackwell 4000" docker compose -f compose.agent.yml up -d --build
# on the dashboard machine:
VLLM_URL=http://pro-max-plus:8000 TELEMETRY_URL=http://pro-max-plus:9101 docker compose -f compose.ui.yml up -d --build
```

- The agent (port 9101) streams the node's real GPU, CPU, memory and power to the dashboard,
  so the telemetry strip shows the node, not the UI machine. NVML works in containers via the
  NVIDIA Container Toolkit; CPU/memory are the host's on Linux. On Windows (Docker Desktop) they
  are the WSL2 VM's, so memory is capped by `.wslconfig`, not the full 128GB.
- Each profile sets vLLM's memory and serving flags (`VLLM_MODEL`, `VLLM_MAX_MODEL_LEN`,
  `VLLM_GPU_MEMORY_UTILIZATION`, `VLLM_KV_CACHE_DTYPE`, `VLLM_QUANTIZATION`) under `env` in
  `profiles/<name>.json`. Set any of them on the container to override.
- Optional dedicated `embed` (port 8001) and `fim` (port 8002) services are available in
  `compose.vllm.yml` / `compose.llamacpp.yml` via `--profile embed` and `--profile fim`. Point the dashboard at the
  embeddings container with `VLLM_EMBED_URL=http://<host>:8001`.
- Extra nodes go in the `DEMO_HOSTS` variable (JSON) with `url` plus optional `telemetry_url`, for
  side-by-side comparison; wattage then comes from each node's agent instead of ssh.

### OpenVINO GenAI (Windows Intel NPU nodes)

Runs natively on Windows via `openvino-genai` (`0.0.0.0:8000`) to target the Intel NPU directly, paired with `compose.agent.yml` for the metrics agent (`:9101`):

```powershell
# 1. Start the OpenVINO GenAI OpenAI-compatible NPU server on Windows
.\scripts\Start-NpuNode.ps1 -Profile ultra5-335   # or ultra7-265hx

# 2. Start the universal metrics agent on :9101
$env:DEVICE_NAME="Ultra 5 335"; docker compose -f compose.agent.yml up -d --build
```

### VS Code Copilot models

The [Copilot Custom Endpoint configuration](docs/copilot-chatLanguageModels.json) connects
VS Code to the fleet through Aperture. Add its provider entry to your VS Code user
`chatLanguageModels.json` (via **Chat: Manage Language Models** and **Add Models** >
**Custom Endpoint**), preserving any existing providers. Update the endpoint URLs if
your Aperture host differs. `not-needed` is a placeholder for this gateway, not an API key;
store any real credentials in VS Code's secret storage rather than in this file.

The [Aperture gateway configuration](docs/aperture-config.hujson),
[Continue configuration](docs/continue-config.yaml), and
[OAI Copilot configuration](docs/oaicopilot-config.json) are separate templates; apply
them in their respective applications after updating the node profiles. All GPU chat
entries across GB10, Blackwell 4000, and RTX 4070 use a standardized 64K context. Copilot's
`maxInputTokens` reserves space for `maxOutputTokens` within those limits. Continue's
autocomplete entries use the optional `fim` service on port 8002.

## The pages

| Page | What it shows | The talking point |
|---|---|---|
| **Overview** | Specs, live GPU/memory/power/CPU charts, readiness lights, memory-use bar, manual model load/unload dock | "AI at the desk side" |
| **Chat** | Streaming chat with local LLMs, live tokens/sec | "ChatGPT-class, fully private" |
| **Model Comparison** | Two modes. *Free prompt:* two models (or two *machines*) side by side — first-token, speed, reasoning vs answer tokens, cost, live wattage + tokens/Wh, plus the memory and context the load actually took. Each pane picks a *loadout* (context window, thinking on/off), and its spec line (MoE or dense, parameters, quantization, max context) is read from the model file itself. *Ladder:* a fixed 8 GB / 76 GB pairing climbs four tasks of rising difficulty, both resident at once, every ✓/✗ stamped by a Python checker | "You choose the trade-offs — and one box holds both choices" |
| **Box Bench** | 14 code-graded accuracy tasks, deterministic scores, leaderboard | "Quality, with receipts" |
| **Build-Off** | Two models build the same brief; results rendered live | "A website for a nickel of tokens" |
| **Vision** | Drop in a photo, the vision model describes it | "The AI can see — locally" |
| **Image Studio** | Stable Diffusion XL text-to-image with step progress | GPU meter pins at 100% |
| **Docs Q&A** | Upload a PDF, ask questions, see cited passages | "Data never leaves the building" |
| **Batch Works** | Bulk jobs (ticket triage, marketing copy) with a live ticker and reasoning toggle | "Your nightly batch job, at desk-side prices" |
| **Agent Works** | One task, three ways: one-shot, everything-pasted-in, and a real tool-calling agent loop — with the step trace, the findings it records, and all three token bills | "This is why agentic AI needs its own hardware" |
| **AI Agent** | NVIDIA NemoClaw status + launch (OpenClaw in an OpenShell sandbox) | "An always-on agent, sandboxed" |
| **Runbooks** | NVIDIA DGX Spark playbooks found in the local clone, flagships pinned | "Practical guides for local AI" |
| **Verticals** | Healthcare, Public Safety (+ Case Works workflow), Legal, Support, Field Service — scenario pages with bundled fictional sample data | Industry aha moments |

The telemetry strip on top is always visible — every demo visibly moves the
silicon — and the **Cloud savings** tile counts every locally generated token
against cloud API rates, climbing live and persisting across sessions.

## Configuration

- **`models.json`** (tracked) — curated model catalog: labels, traits, role
  recommendations (workhorse / vision / fast / reasoner), install tiers.
  Any model served by vLLM appears in the dashboard automatically; this
  file only adds the polish. Vet candidates with `scripts/certify.sh`.
- **`DEMO_HOSTS`** (stack variable; see `demo-config.example.json` for the shape) —
  companion inference hosts and role overrides.

## Architecture

- `server/` — FastAPI backend: telemetry sampler (NVML + /proc → SSE),
  streaming proxy to vLLM OpenAI-compatible endpoints (local + configured companion hosts),
  per-request reasoning control, in-process SDXL, in-memory RAG, structured-
  output Case Works stages, code-graded bench, token-savings ledger.
- `static/` — vanilla JS single-page frontend; Chart.js and marked.js
  vendored locally (no CDN — works fully offline).
- `docs/` — PDFs auto-indexed into Docs Q&A at startup. Bundled samples are
  clearly fictional; drop real ones in freely (they stay local).
- `agent-workspace/` — the read-only file tree Agent Works points its agent at,
  one folder per task. Everything in it is fictional. Tools are confined to
  this directory and can only read, list, search, and add up — an agent can't
  surprise you mid-demo.

## Before a customer call (2 minutes)

1. Check the **Demo readiness** lights on Overview — all green.
2. Warm up what you'll use: **Warm up** in Image Studio, or load your chat
   model from the **Model dock**.
3. Optional: upload the customer's PDF in Docs Q&A ahead of time.

## Troubleshooting

| Symptom | Fix |
|---|---|
| Red "AI engine" light | Check the compute node's container is running (`docker compose -f compose.vllm.yml ps` or `compose.llamacpp.yml`) and that `VLLM_URL` is reachable from the dashboard container |
| First reply slow, "Loading the model into memory…" | Normal cold load — pre-warm via the Model dock |
| "Can't reach the demo server" | Check the dashboard container is running; restart the stack in Dockhand |
| Companion box offline in Model Comparison | Check its vLLM server is running and reachable, and that its entry in `DEMO_HOSTS` is correct |
| Ladder mode's run button is greyed out | It needs both audited models served by vLLM |
| Telemetry flat at zero | `nvidia-smi` to confirm the driver is up |

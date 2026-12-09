# Local LLM — hardware reality, model choice, and API layer

## 1. The truth about "the best OpenAI model" on an Orin Nano 8 GB

The only OpenAI open-weight family is **gpt-oss** (Apache-2.0 license):

| Model | Parameters | Minimum memory | Runs on Orin Nano 8 GB? |
|---|---|---|---|
| `gpt-oss-120b` | 120 B (MoE) | ~64 GB | ❌ |
| `gpt-oss-20b` | 21 B total / 3.6 B active, MXFP4 | **~16 GB** | ❌ |

Jetson AI Lab itself lists `gpt-oss-20b` as **AGX Orin 16 GB+**. On 8 GB unified memory it only
"runs" with massive offload to NVMe: ~1–3 tok/s and minimal context. For a coding agent (20–60
calls per task) that is unusable — a 10-minute session becomes 2 hours.

**Honest conclusion:** no OpenAI model fits your kit with usable quality. The right path is to use
the **best open model that fits** and keep `gpt-oss` documented as an option for when you have
16 GB+ (second Jetson, AGX Orin, or an RTX card in the x86 box).

## 2. What actually fits and performs

Independent measurements on the Orin Nano 8 GB (JetPack 7.2, `llama.cpp` with CUDA sm_87, MAXN_SUPER):

| Class | Model (Q4_K_M) | Size | tok/s (generation) | Viable context | Verdict |
|---|---|---|---|---|---|
| 1–2 B | Gemma 3 1B / Llama 3.2 1B | 0.8–1.0 GB | **35–45** | 32k | Fast, but weak at code |
| 3–4 B | **Qwen 3.5 4B** / Llama 3.2 3B | 2.2–2.6 GB | **18–25** | 16k | ✅ **lab default** |
| 8–9 B | **Qwen 3.5 9B** / Qwen 3 8B | 4.7–5.2 GB | **9–13** | 8k (4k as a k3s node) | ✅ "quality" profile |
| 20 B+ | gpt-oss-20b | 12–13 GB | 1–3 (offload) | 2k | ❌ |
| 27 B+ | Qwen 3.8 27B | ~16 GB | — | — | ❌ |

Measured references: 7B Q4_K_M ≈ **12.4 tok/s** (llama.cpp) vs **6.4 tok/s** (Ollama) — hence the
runtime choice. Qwen3 8B Q4_K_M loads 37/37 layers on the GPU at 4,096 context.

### Model profiles (parameterized in `ansible/group_vars/jetson.yml`)

| Profile | Model | Use | Context | RAM |
|---|---|---|---|---|
| `fast` (default) | Qwen 3.5 4B Instruct | autocomplete, chat, short tasks, agent | 16k | 3.0 GB |
| `code` | Qwen 3.5 4B (or Coder 7B if it fits) | code editing, refactor | 8k | 3.5 GB |
| `deep` | Qwen 3.5 9B / Qwen 3 8B | reasoning, review, planning | 8k | 5.0 GB |
| `embed` | `bge-m3` or `nomic-embed-text` | RAG, semantic search | 8k | 0.6 GB |
| `vision` | Qwen 3 VL 4B (optional) | screenshots, diagrams | 4k | 3.5 GB |

Profile switching: `llama-swap` (or two units with systemd activation). Never two large models at
once — OOM is guaranteed.

## 3. Runtime: bare-metal llama.cpp (systemd) on the Jetson

No platform container: the binary runs directly on JetPack, managed by Ansible + systemd.

```bash
# build (host, no Docker) — ~8 min on the Orin Nano
cmake -B build \
  -DGGML_CUDA=ON \
  -DCMAKE_CUDA_ARCHITECTURES="87" \
  -DGGML_CUDA_F16=ON -DGGML_CUDA_FA=ON -DGGML_CUDA_GRAPHS=ON \
  -DLLAMA_CURL=OFF -DCMAKE_BUILD_TYPE=Release
cmake --build build -j6 --target llama-server llama-bench
sudo install -m755 build/bin/llama-* /opt/llama/bin/
```

Flags calibrated for 8 GB unified memory (`deep` profile, 9B + 8k):

```
llama-server \
  --model /opt/models/qwen3.5-9b-instruct-q4_k_m.gguf \
  --host 0.0.0.0 --port 8080 \
  --n-gpu-layers 99 \
  --ctx-size 8192 \
  --flash-attn on \
  --cache-type-k q8_0 --cache-type-v q8_0 \
  --jinja \
  --parallel 1 \
  --threads 6 \
  --metrics
```

`/etc/systemd/system/llama-server.service` (templated by the role, `Restart=always`,
`LimitNOFILE=65535`, `EnvironmentFile=/etc/llama/env`).

Non-obvious things that prevent 80% of the problems:

1. `gdm3` disabled → frees ~600 MB (critical for 9B).
2. `nvpmodel -m 0` (MAXN_SUPER) + `jetson_clocks` at boot (unit `jetson-perf.service`).
3. `--cache-type-k/v q8_0` halves the KV cache with negligible loss.
4. `--parallel 1`: with 2 concurrent slots the KV cache doubles and overflows.
5. `--jinja` is mandatory for correct tool calling (agents).
6. `systemctl restart llama-server` fixes unified-memory fragmentation after many hours.
7. NVMe is mandatory: loading 5 GB from microSD takes ~40 s; from NVMe, ~4 s.

## 4. API layer: LiteLLM Proxy

```
OpenCode / Cursor / Continue / LangChain / your own app
            │  OpenAI-compatible /v1
            ▼
     LiteLLM Proxy  (llm.lab.internal)
       ├── per-project virtual keys + budget + rate limit
       ├── fallback: fast → deep → (optional) external provider
       ├── exact/semantic cache in Valkey
       ├── tracing and cost per request → Langfuse
       └── /v1/chat/completions, /v1/embeddings, /v1/models, /v1/rerank
            ▼
     llama-server (jetson-01:8080)
```

`litellm/config.yaml`:

```yaml
model_list:
  - model_name: lab-fast
    litellm_params:
      model: openai/qwen3.5-4b
      api_base: http://llama.ai.svc.cluster.local:8080/v1
      api_key: "sk-none"
  - model_name: lab-deep
    litellm_params:
      model: openai/qwen3.5-9b
      api_base: http://llama-deep.ai.svc.cluster.local:8080/v1
      api_key: "sk-none"
  - model_name: lab-embed
    litellm_params:
      model: openai/bge-m3
      api_base: http://embed.ai.svc.cluster.local:8080/v1

litellm_settings:
  drop_params: true
  request_timeout: 300
  cache: true
  cache_params: { type: redis, host: cache.data.svc.cluster.local, port: 6379 }
  callbacks: ["langfuse"]

router_settings:
  fallbacks: [{ "lab-fast": ["lab-deep"] }]
  num_retries: 1
  allowed_fails: 1
```

Virtual key per project (what you hand to the team/app):

```bash
curl -X POST https://llm.lab.internal/key/generate \
  -H "Authorization: Bearer $LITELLM_MASTER_KEY" \
  -d '{"models":["lab-fast","lab-embed"],"max_budget":2.0,"key_alias":"app-crm-dev"}'
```

## 5. OpenCode integration

`~/.config/opencode/opencode.json`:

```json
{
  "$schema": "https://opencode.ai/config.json",
  "provider": {
    "lab": {
      "npm": "@ai-sdk/openai-compatible",
      "name": "Lab Local (Jetson)",
      "options": {
        "baseURL": "https://llm.lab.internal/v1",
        "apiKey": "{env:LAB_LLM_KEY}"
      },
      "models": {
        "lab-fast": { "name": "Qwen3.5-4B (fast)", "tool_call": true, "limit": { "context": 16384, "output": 4096 } },
        "lab-deep": { "name": "Qwen3.5-9B (deep)", "tool_call": true, "limit": { "context": 8192, "output": 2048 } }
      }
    }
  },
  "model": "lab/lab-fast"
}
```

`export LAB_LLM_KEY=sk-...` (the LiteLLM virtual key).

The same endpoint serves Cursor, Continue.dev, Zed, LangChain, LlamaIndex, n8n, Dify — any client
that speaks OpenAI. That is the point: **one contract, N clients**.

## 6. Quality vs. speed: calibrated expectations

With a local 4B you get something between GPT-3.5 and GPT-4o-mini on short coding tasks. It is not
Claude/GPT-5. For the lab, the right design is:

- **`lab-fast`** for 80% of the day (autocomplete, tests, scripts, small refactors).
- **`lab-deep`** for review and planning, accepting 3–4× more latency.
- **Optional external fallback** in LiteLLM (`fallback_to_cloud: true`) for tasks the local model
  cannot handle — without switching tools, only models.
- **Langfuse** measuring tokens, latency, and cost per session: you see exactly where local stops
  being worth it.

## 7. Alternatives if the x86 box ever gets a GPU

| Scenario | Gain |
|---|---|
| RTX 3060 12 GB in `srv-lab-01` | runs `gpt-oss-20b` MXFP4 at ~40 tok/s, Qwen 14B Q4 comfortably |
| Second Jetson Orin Nano (cluster) | tensor parallelism across 2 nodes, 16 GB aggregate → `gpt-oss-20b` viable |
| AGX Orin 32/64 GB | `gpt-oss-20b` + 32k ctx, Qwen 30B-A3B |

None of this changes the design: LiteLLM abstracts the backend. Swapping models = editing one line
in versioned `config.yaml`.

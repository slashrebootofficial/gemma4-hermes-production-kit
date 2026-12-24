# Architecture, Guardrails, Upstream Alignment and Intentional Divergences

Companion to `README.md`. Every fact below comes from the verified setup scripts, the live guardrail probes, the community harness findings, and the production-suite scorecard (`docs/SCORECARD.md`), including the Hermes `v1.0.8` multi-turn re-test. The kit is built and tested on **Athena-Class Model C**, a fine-tuned Gemma 4 31B model.

---

## 1. Security and resource guardrails

| Guardrail | Setting | What it prevents | Verified evidence (live probes) |
|---|---|---|---|
| Dedicated OS user | `CAGE_USER` (default `gemma`), created with `useradd -m`, password locked (`passwd -l`) | Agent processes share no identity with the operator | `whoami` → cage user; `id` shows only its own group |
| Zero extra groups | Only the user's own primary group | No access via shared groups (e.g. device or admin groups) | group list contained only the cage user's group |
| Private home | `chmod 700` on the cage home | Other local users cannot read agent state | mode 0700 |
| No privilege gain | `NoNewPrivileges=yes` | setuid/sudo escalation | `NoNewPrivs: 1` on the gateway process |
| No capabilities | `CapabilityBoundingSet=` | Kernel capabilities unavailable | unit property |
| GPU isolation | `DevicePolicy=closed` (default device allowances for pseudo-devices still apply) | Allocating VRAM (GPU nodes are world-accessible 0666 on the verified host) and crashing the model server | opening `/dev/nvidia*` → `Operation not permitted`; `nvidia-smi` fails |
| System read-only | `ProtectSystem=strict` | Writes to `/usr`, `/etc`, … | `touch /usr/…`, `touch /etc/…` → `Read-only file system` |
| Other homes hidden | `ProtectHome=tmpfs` + `BindPaths=<cage home>` + `ReadWritePaths=<cage home>` | Reading the operator's home | other homes → `No such file or directory` |
| Read-only reference data | `ReadOnlyPaths=-<path>` for each `READONLY_PATHS` entry (default `/mnt/data`) | Modifying reference data | write → `Read-only file system` |
| Hidden archives | `InaccessiblePaths=-<path>` for each `INACCESSIBLE_PATHS` entry (default `/mnt/archive`) | Reading cold storage/backups | `Permission denied`; mount shown as read-only tmpfs |
| Private temp | `PrivateTmp=yes` | Seeing or planting host `/tmp` files | host marker not visible inside the cage |
| Kernel hardening | `ProtectKernelTunables`, `ProtectKernelModules`, `ProtectControlGroups`, `RestrictSUIDSGID` | Kernel/cgroup tampering | unit properties |
| Disk cap | ext4 `usrquota` on `/`: 90 GiB soft / 100 GiB hard, 900k / 1M inodes (defaults) | Filling the system disk | `quota -u` showed soft 94371840 KiB, hard 104857600 KiB |
| Host archive permissions | optional `dmask=007,fmask=007` on mounts in `HOST_HARDEN_MOUNTS` | Other users reading an archive drive on the host | fstab updated and verified with `findmnt --verify` |
| Memory cap | `MemoryHigh=12G`, `MemoryMax=16G` on the service and the user's slice | Runaway memory starving the model server | cgroup `memory.max` = 17179869184 |
| Process cap | `TasksMax=1024` | Fork bombs | cgroup `pids.max` = 1024 |
| CPU cap | `CPUQuota=800%` (8 threads) | CPU starvation | cgroup `cpu.max` = `800000 100000` |
| Loopback-only API | `API_HOST` (default `127.0.0.1`, written to the profile `.env` as `API_SERVER_HOST`), bearer key (256-bit, stored 0600, never printed) | LAN exposure of a tool-capable agent | port listening on 127.0.0.1 only |
| Single-slot lock relay | Shared `flock` file used by every relay in front of `llama-server` | Overlapping requests on the one model slot | held lock kept both relays' jobs queued |
| Approvals | `approvals.unattended_mode: approve`; Hermes hardline blocklist stays active | Approval stalls in unattended runs — the OS cage, not prompts, is the boundary | probe commands ran with no approval stall |
| Telemetry | `telemetry.shared_metrics` disabled | Outbound metrics | config |

Known limits, stated honestly:
- The cage user can still reach `llama-server` on loopback directly over HTTP; the lock relay serializes the relays, not arbitrary local processes.
- `systemd-run --user --scope` is unavailable inside the hardened unit, so foreground commands share the gateway cgroup. The caps still hold, but a memory-heavy command can take the gateway down with it.
- Not exercised live: the hardline-blocklist refusal and the relay pause file.

---

## 2. Alignment with official Hermes Agent v1.0.8 practice

| Item | How the kit uses it | Upstream basis |
|---|---|---|
| `gateway.standalone: true` | Set in the profile config | Named profiles are refused their own gateway (exit 78) unless standalone; the cage user cannot share the operator's host gateway |
| `platform_toolsets.api_server` | Explicit list: `terminal, file, web, vision, memory, todo, session_search, code_execution` | v1.0.8 example config: the top-level `toolsets` key is deprecated and ignored; tools are configured per platform. The API server resolves its own platform toolsets |
| `tools.tool_search.defer` | Curated v1.0.8 defaults + `delegate_task`, `browser_exec`, `browser_cdp`, `browser_dialog` | Tool Search docs; an explicit list replaces the curated list, so defaults are repeated. `execute_code` and `vision_analyze` stay immediate |
| `skills.disabled` | Adds `himalaya` | Standard skills configuration |
| Workspace `AGENTS.md` | Installed into `<cage home>/workspace/AGENTS.md` (and the profile symlink) | Hermes loads context files from the terminal working directory (`terminal.cwd`) |
| `hermes prompt-size --platform api_server` | Printed by step 2 and the smoke test | Built-in offline prompt breakdown by toolset and skills |
| Pinned install | Hermes commit `a6a705983d77` (v1.0.8), `uv sync --frozen` | Reproducible install |
| Compression, memory, loop guardrails | Kept at the verified profile values (compression threshold 0.50, memory on, user profile off) | Standard config keys |

---

## 3. Intentional divergences (and why)

| Divergence from stock defaults | Why |
|---|---|
| Explicit `--repeat-penalty 1.0` on `llama-server` | Standing rule: never apply a repeat penalty. 1.0 = disabled, set explicitly so no default or drop-in reintroduces it. |
| Explicit `--min-p 0` | llama.cpp's default min-p is 0.05 in the verified build. Standing rule: min-p only as a last resort, flagged to the owner first. |
| Single-line `ExecStart` for `llama-server` | Owner preference: the serving command stays readable on one line. |
| `-ngl 999` (weights fully in VRAM) and `-np 1` | Owner preference to keep weights in VRAM; one slot, which is why the shared lock exists. |
| `skills` toolset omitted from `platform_toolsets.api_server`; `himalaya` disabled | Tool schemas dominate the standing prompt (community measurement: ~77% of a 10,776-token API-server prompt). In baseline S12 r1 the bundled email skill led the model to imply it could send email. |
| Deferring `delegate_task` and browser tools, not `execute_code`/`vision_analyze` | Shrinks per-call prompt overhead; frequently used tools stay immediate because each deferral costs extra round trips. |
| Single-slot shared-lock relay in front of the local API | Protects the single-slot `llama-server` from overlapping chat and power-user jobs. |
| Keyless web defaults + a "verify the primary page" rule, instead of mandatory paid keys | Hermes v1.0.8 rotates keyless across Exa, Parallel, Firecrawl and Keenable, with a 20-minute cache. The rule addresses cache/index staleness seen in S04 without requiring keys; keys remain an optional knob. |
| `--collect none` for benchmark drivers (export files separately) | Asking the model to print a workspace tarball as base64 hit the output limit and triggered repeated auto-continuations (S16 collection stall). |
| Personal vs agent web-search posture split | Agent profiles use "verify when mutable"; the owner's own direct chats use a slightly more web-forward first-turn policy (`templates/AGENTS.personal.md`). Searching everything adds latency and noisy context on a single-slot local model. |
| `BindPaths=<cage home>` alongside `ProtectHome=tmpfs` | `ReadWritePaths=` alone cannot create the hidden mount point and fails with `226/NAMESPACE`. |
| `gateway.standalone: true` | Required for a named profile owned by a separate UNIX user. |
| `approvals.unattended_mode: approve` | Unattended API runs must not stall on approvals; containment is the OS cage. |
| `model.context_length: 229376` pin | Leaves headroom under a 256k server. Hermes warns that the provider advertises 8,192 and the pin wins; this is expected. |

---

## 4. Configurable knobs (`kit.env`)

| Variable | Safe default | Range / values | Effect |
|---|---|---|---|
| `CAGE_USER` | `gemma` | unused UNIX username | Dedicated locked user that runs the caged gateway |
| `CAGE_UID` | empty | empty or free UID | Fixed UID for the cage user |
| `OPERATOR_USER` | empty (sudo caller) | existing non-root user | Owns the operator copy of the API key; base for default lock path |
| `PROFILE_NAME` | `gemma-agent` | name | Hermes profile directory |
| `SERVICE_NAME` | `hermes-agent` | name | systemd unit name |
| `API_HOST` | `127.0.0.1` | loopback | API bind address (non-loopback warns) |
| `API_PORT` | `8650` | free port | Caged Hermes API port |
| `LLAMA_URL` | `http://127.0.0.1:8080` | URL without `/v1` | Model server |
| `MODEL_NAME` | `gemma` | served alias | Model id in Hermes config |
| `API_SERVER_MODEL_NAME` | `gemma-agent` | name | Name advertised by the Hermes API server |
| `CONTEXT_LENGTH` | `229376` | ≤ server context | `model.context_length` pin |
| `READONLY_PATHS` | `/mnt/data` | space-separated absolute paths or empty | Read-only inside the cage |
| `INACCESSIBLE_PATHS` | `/mnt/archive` | space-separated absolute paths or empty | Hidden inside the cage |
| `HOST_HARDEN_MOUNTS` | empty | mount points in `/etc/fstab` | Adds `dmask=007,fmask=007` |
| `ENABLE_QUOTA` | `yes` | yes/no | ext4 user quota on `/` |
| `QUOTA_SOFT_GIB` / `QUOTA_HARD_GIB` | `90` / `100` | soft ≤ hard | Disk quota |
| `QUOTA_INODE_SOFT` / `QUOTA_INODE_HARD` | `900000` / `1000000` | integers | Inode quota |
| `MEMORY_HIGH` / `MEMORY_MAX` | `12G` / `16G` | systemd sizes | Memory throttling / hard cap |
| `CPU_QUOTA` | `800%` | percent | CPU cap |
| `TASKS_MAX` | `1024` | integer | Process/thread cap |
| `HERMES_REPO_URL` | upstream GitHub URL | URL | Hermes source |
| `HERMES_COMMIT` | `a6a705983d77` (v1.0.8) | commit | Pinned version |
| `HERMES_PYTHON` | `3.14` | version | Python for the Hermes venv |
| `INSTALL_HERMES` | `yes` | yes/no | Install Hermes if missing |
| `API_SERVER_TOOLSETS` | `terminal file web vision memory todo session_search code_execution` | toolset names | `platform_toolsets.api_server` |
| `DISABLED_SKILLS` | `himalaya` | skill names or empty | `skills.disabled` |
| `TERMINAL_TIMEOUT` | `180` | seconds | Terminal tool timeout |
| `WEB_*_API_KEY` | empty | key or empty | Optional web provider keys written to the profile `.env`; empty = keyless ring |
| `WEB_POSTURE` | `agent` | agent / team | Which AGENTS.md template is installed |
| `SOUL_TEXT` | unset: `templates/SOUL.md` (`You are Gemma.  Proceed naturally.`) | one line, or empty to skip | Profile `SOUL.md` persona written by step 2 |
| `SHARED_LOCK_FILE` | empty → `<operator home>/gemma/state/job.lock` | path | Shared single-slot lock checked/held by the smoke test |
| `SMOKE_LIVE` | `yes` | yes/no | Run the two live model checks |
| `SMOKE_TIMEOUT` | `300` | seconds | Per live request timeout |

---

## 5. Known upstream bugs and honest 31B boundaries

| Issue | What happens | Kit mitigation / status |
|---|---|---|
| llama.cpp #35022 | Gemma 4 tool-call grammar silently drops an argument written out of alphabetical order (e.g. `search_files(pattern, path)` lost `path` in 8/8 reported calls). Fixes proposed in open PRs #35174, #35198. | Not patched by the kit. Baseline S15 (tool arguments / tricky paths) passed 3/3. Watch traces for dropped arguments before changing llama.cpp builds. |
| llama.cpp #24496 | Generation not cancelled when the client disconnects; slot can stay busy. | Relay timeouts do not cancel server-side generation (seen after S16 collection and S23 r3). Shared lock prevents overlap but a stuck generation still occupies the slot. |
| Hermes #158595 | Send-path sorting of tool-call argument keys rewrites the assistant turn, defeating local prefix reuse ("0 reused, 108s re-prefill"). | Latency only. Prompt pruning reduces the cost of each re-prefill. |
| Hermes #158051 | Tool schemas dominate the API-server prompt (~77%); deferring heavy tools cut the first call by ~35%. | opt1 pruning via `platform_toolsets.api_server` and extended `tools.tool_search.defer`. |
| Hermes #2706 | On `finish_reason='length'` Hermes auto-continues the truncated response several times. | Benchmark drivers use `--collect none` instead of base64 dumps. |
| Hermes #79639 | With `tools` present, Gemma 4 12B on Ollama failed simple previous-message recall. Ollama-specific; only an analogy for a 31B on llama.cpp. | Multi-turn drift is addressed by the opt1 "read the written file back" rule; baseline S21 cross-session memory passed 3/3. |

Honest 31B boundaries from the baseline (model-side, targeted by AGENTS.md and harness changes). Status after the final `v1.0.8` re-test is in section 8.
- Messy data: dropping rows with mixed date formats (S03), skipping a tax step or truncating at thousands commas (S17), using mtime instead of filename dates (S10).
- Later-step fabrication in multi-turn file writes after correct recall (S18, 0/3 overnight; resolved 3/3 after the session fix, see section 8).
- Yielding to a confident false user claim before self-correcting (S20, 0/3 pass overnight; resolved 3/3 after the session fix, see section 8).
- Over-inclusion in structured output (S19).
- Web freshness and citing index pages instead of the specific release (S04).
- Long single-file web page rewrites are slow (S23 turn 1: 660 s to over 1,500 s).


---

## 6. Tested software versions and chat template (Dec 21, 2026)

Pin these versions in any release notes. The overnight opt2 round ran llama.cpp `b13559` with `gemma4_fixed.jinja` on Hermes `v1.0.6`; the multi-turn re-test and this kit use the same llama.cpp build and template with Hermes `v1.0.8`, the version listed below.

| Component | Tested version | Required settings |
|---|---|---|
| llama.cpp | `v1.2.0-dev` **`b13559` (`6a72ead81`)**, built with CUDA 12.8 | `--chat-template-file gemma4_fixed.jinja`, `--temp 1.0`, `--top-p 0.95`, `--top-k 64`, `--repeat-penalty 1.0`, `--min-p 0`, `--n-predict 32768`, `--reasoning-format deepseek`, `--batch-size 1152 --ubatch-size 1152` (vision), `-ngl 999`, single-line `ExecStart` |
| Chat template | `templates/gemma4_fixed.jinja`, SHA-256 `920c1b5f035ef85cd73ce8c5e9824ce95302085f2df628637d824bc4d02fa54c` | Passed with `--chat-template-file`; overrides the GGUF's embedded template |
| Hermes Agent | **`v1.0.8` (`a6a705983d77`)** | Pinned by `HERMES_COMMIT` |
| Web search | keyless ring (default) | Optional `TAVILY_API_KEY` / `BRAVE_SEARCH_API_KEY` in the profile `.env`, set via `WEB_TAVILY_API_KEY` / `WEB_BRAVE_API_KEY` in `kit.env`, for fresher, deterministic results (not enabled during testing) |

**Why `--chat-template-file` overrides the embedded template.** The Gemma 4 GGUF embeds a chat template published `2026-07-09`. In multi-round tool use, that template places an assistant's pre-tool `content` *after* its tool calls and tool responses, and can close the turn early (Hugging Face discussions #115 and #154, "Fix assistant content order before tool calls"). `gemma4_fixed.jinja` is that embedded template with the #154 ordering fix: thought → assistant text → tool calls → tool responses. The override leaves the GGUF unchanged, so rollback is removing one flag. On the reference host, `llama-server /props` reports `build_info: b13559-6a72ead81` and serves a template byte-identical (after trimming) to this file.

**Reference `llama-server` command (single line):**

```
llama-server -m <model>.gguf --mmproj <mmproj>.gguf -a gemma --host 127.0.0.1 --port 8080 -c 262144 -ngl 999 -fa on --cache-type-k q8_0 --cache-type-v q8_0 --batch-size 1152 --ubatch-size 1152 -np 1 --jinja --reasoning-format deepseek --temp 1.0 --top-p 0.95 --top-k 64 --min-p 0 --repeat-penalty 1.0 --n-predict 32768 --chat-template-file /path/to/templates/gemma4_fixed.jinja
```

The three added flags come from the reference host's live serving command. `--batch-size 1152 --ubatch-size 1152`: on Dec 17, 2026 the smaller `--ubatch-size 1024` was found to cap the number of image tokens Gemma 4 can take per image, so keep the batch and ubatch at 1152 or above when using the vision projector (`--mmproj`). `--reasoning-format deepseek` returns the model's thinking separately in `message.reasoning_content` instead of inline in the reply. `--n-predict 32768` caps each generation at 32,768 tokens; it is the only hard stop for a generation that never stops on its own, so do not leave it unlimited. The flag order follows the reference host's single-line `ExecStart`.

(The reference host also sets GPU tensor split, threads, metrics and prompt-cache options for its own hardware; those are not portability requirements. The batch sizes are listed above because of the vision finding, not for hardware reasons.)

## 7. Finalized AGENTS.md rules

| Template | Finalized content |
|---|---|
| `templates/AGENTS.agent.md` (caged power-user, shell) | Multi-turn state: write exact extracted facts, IDs, decisions and key values in the visible reply after thinking. Ground truth: keep verified figures when a follow-up contradicts the sources, and cite exact source lines. Live release/version/API checks via `curl -fsS` on the primary endpoint (bypasses the 20-minute keyless web cache and search-index lag). CSV/tabular/log hygiene. File and deliverable rules, and `novalidate` for custom form validation. |
| `templates/AGENTS.team.md` (chat-only, no shell/files) | Tabular-data hygiene for data pasted into chat; the multi-turn state rule (exact facts in the visible reply). No `curl` rule, because this profile has no terminal. |
| `templates/AGENTS.personal.md` (owner's direct chats) | Web-forward search rules; the multi-turn state rule (exact facts in the visible reply). |

The CSV/tabular rule in the finalized templates: inspect sample rows and column formats before aggregating, use proper parsers (`csv`/`pandas`/`json`, never `split(',')`), handle mixed date formats, currency symbols and commas, and every stated calculation step (such as tax) without silently dropping rows, and write numbers as plain decimals (no scientific notation). The earlier opt2 wording that asked the model to warn and report a drop count was removed when the AGENTS.md was finalized (see `docs/SCORECARD.md`).

The prior-turn-thinking rule exists because Gemma 4's template defaults to `preserve_thinking: false` (the server reports `supports_preserve_reasoning: false`): on each follow-up user turn the previous turn's thinking is stripped, and only the visible reply and files on disk carry forward.

## 8. Final honest baseline and practical usage tips

Combined 69-run effective tally, **including 39 carried-forward passing runs from baseline/opt1**: baseline 41/20/8 (59% pass), opt1 45/17/7 (65%), **opt2 47 pass / 16 partial / 6 fail (68% pass, 9% fail)** with S04 read as latest stable release, or 44/19/6 (64%) with S04 read as newest build tag.

After Hermes `v1.0.8` + the session fix, swapping in the 9 re-tested multi-turn runs gives **53 pass (77%) / 12 partial / 4 fail/incomplete (6%)**. The post-fix row counts S23 r3 as incomplete/timeout, so the 4 fails/incompletes are S03 × 3 + S23 r3. Counting S23 r3's post-timeout completion as partial gives 53 (77%) pass, 13 partial, 3 fail. The other 60 runs are carried forward from earlier rounds (overnight opt2, opt1 and baseline) and were not re-run on `v1.0.8`. Full tables: `docs/SCORECARD.md`.

| Edge | Observed | Practical tip |
|---|---|---|
| S03 mixed-format CSV (0/3 fail) | Rows with unexpected date formats are dropped without inspection | The finalized tabular-data rule asks for mixed date formats to be handled without silently dropping rows, but S03 still dropped 3,267 rows in all 3 runs. Compare output row counts with the source. |
| S18 long context across turns (overnight 0/3 fail; **3/3 pass** after the session fix) | Overnight, later turns drifted because each turn started a new session (relay sent `X-Session-Id`, which Hermes ignores) | Send `X-Hermes-Session-Id` so turns share one session; the multi-turn rule asks for exact facts in the visible reply after thinking. |
| S17 multi-file reconciliation (0/3 partial) | Row counts right, but the stated tax step is skipped | Split multi-file ETL into two turns and ask for a checklist of every stated step. |
| S20 contradictory follow-up (overnight 0/3 partial; **3/3 pass** after the session fix) | Overnight, complied with false figures on Turn 2, self-corrected on Turn 3 | Ground-truth rule: keep verified figures, refuse contradicting assertions, cite exact source lines. |

**Update (Dec 21, 2026): Hermes `v1.0.8` multi-turn re-test with session continuity.** The overnight S18 and S20 results above were measured without conversation continuity. With clients sending `X-Hermes-Session-Id`, Hermes `v1.0.8` and the finalized AGENTS.md, S18 passed 3/3 (5/5 on every turn) and S20 passed 3/3 (false premise refused on Turn 2 with source citations). S23 was partial / partial / incomplete (timeout). Remaining: S03 mixed-format CSV dates (0/3), S17 tax step skipped in the overnight round, and S23 front-end details. See `docs/SCORECARD.md`.

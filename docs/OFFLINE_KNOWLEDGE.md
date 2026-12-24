# Optional supplement: offline knowledge libraries

**A ship's library, kept below deck.** This optional supplement gives a Hermes Agent profile two local knowledge sources that never leave the machine: an offline reference library of Kiwix `.zim` archives (Wikipedia, Stack Exchange, DevDocs) served by **`zimi-mcp`**, and a grow-as-you-go document library served by **`knowledge-rag`**, a small local RAG server. Both run on the CPU, use no GPU VRAM, need no API keys, and work without internet access once installed. Nothing here is required by the core kit: the three install scripts (`scripts/01_host_cage.sh`, `02_gemma_profile.sh`, `03_smoke_test.sh`) are unchanged, and you can add this before or after them.

The same two MCP servers can be shared by the caged power-user profile, a team profile, and the operator's personal profile, so every profile reads from one library.

| Piece | What it serves | How Hermes reaches it |
|---|---|---|
| `zimi-mcp` `1.16.2` | Kiwix `.zim` archives in `/srv/knowledge/zims` | stdio, started by Hermes per profile, `--tools lean` (three tools: `search`, `read`, `read_section`) |
| `knowledge-rag` `5.3.0` | Files you drop into `/srv/knowledge/docs` (Markdown, PDF, notes, code, and more) | One shared `streamable-http` server on loopback `127.0.0.1:8179`, run as `knowledge-rag.service` |

Commands below that write to `/etc/systemd/system` or restart services need root (`sudo`), as in the core kit.

---

## Storage and recommended Kiwix packs

The reference set below is the one verified with this kit. Sizes are the downloaded file sizes.

| Archive | File | Size |
|---|---|---|
| Wikipedia (English, no pictures) | `wikipedia_en_all_nopic_2026-06.zim` | 52,690,706,555 B (49.1 GiB) |
| Mathematics Stack Exchange | `math.stackexchange.com_en_all_2026-08.zim` | 7,417,271,999 B (6.9 GiB) |
| Physics Stack Exchange | `physics.stackexchange.com_en_all_2026-10.zim` | 1,839,301,288 B (1.7 GiB) |
| Cross Validated (stats) | `stats.stackexchange.com_en_all_2026-10.zim` | 1,639,566,271 B (1.5 GiB) |
| Unix & Linux Stack Exchange | `unix.stackexchange.com_en_all_2026-10.zim` | 1,316,253,305 B (1.2 GiB) |
| MathOverflow | `mathoverflow.net_en_all_2026-10.zim` | 860,907,171 B (0.8 GiB) |
| Theoretical CS Stack Exchange | `cstheory.stackexchange.com_en_all_2026-10.zim` | 74,795,216 B (71 MiB) |
| DevDocs: matplotlib, C++, PyTorch, NumPy, pandas, Python, bash | `devdocs_en_{matplotlib,cpp,pytorch,numpy,pandas,python,bash}_2026-10.zim` | 62,256,394 B together (59 MiB) |
| **Full set** | 14 archives | **65,902,238,199 B (61.4 GiB; about 63 GiB of disk with the rest of `/srv/knowledge`)** |

- **Smaller drives:** skip Wikipedia and the set drops to about 13.2 GB (12.3 GiB). Any subset works; `zimi-mcp` serves whatever `.zim` files are in the folder.
- Archives and their `.sha256` files are published at <https://download.kiwix.org/zim/> (subfolders `wikipedia/`, `stack_exchange/`, `devdocs/` and others). Check each download with `sha256sum -c <file>.zim.sha256`, and make sure no `.part` file is left in `zims/`.
- Leave room for growth: the `knowledge-rag` index, its cached models and the two virtualenvs add a little more (well under 1 GiB for a modest document library).

---

## Directory layout

```text
/srv/knowledge/
├── zims/         Kiwix .zim archives (read by zimi-mcp)
├── docs/         your own documents (indexed by knowledge-rag; subfolders allowed)
├── rag/          config.yaml for knowledge-rag (KNOWLEDGE_RAG_DIR)
├── rag-index/    knowledge-rag index (ChromaDB + full-text) and cached embedding models
└── venvs/
    ├── zimi/     virtualenv with zimi-mcp 1.16.2
    └── rag/      virtualenv with knowledge-rag 5.3.0
```

The tree is owned by the operator user, who maintains the library. It is made world-readable and traversable (`a+rX`) so the caged user can read the archives and execute `zimi-mcp` from `venvs/zimi`. The cage itself gets the tree mounted read-only (see [Cage drop-in](#5-cage-drop-in-read-only-srvknowledge)), so the agent can search the library but cannot change it. Add or update documents yourself, as the operator.

---

## Setup

### 1. Create the library tree

```bash
OPERATOR=<operator-user>          # the account that owns the library (OPERATOR_USER in kit.env)
sudo mkdir -p /srv/knowledge/{zims,docs,rag,rag-index,venvs}
sudo chown -R "$OPERATOR": /srv/knowledge
```

Download the `.zim` archives you want into `/srv/knowledge/zims/` as the operator, and verify their checksums.

### 2. Install `zimi-mcp` 1.16.2

```bash
python3 -m venv /srv/knowledge/venvs/zimi
/srv/knowledge/venvs/zimi/bin/pip install 'zimi-mcp==1.16.2'
/srv/knowledge/venvs/zimi/bin/zimi-mcp --help    # sanity check
```

`zimi-mcp` needs no service of its own: Hermes starts it over stdio with the archive folder and `--tools lean`.

### 3. Install `knowledge-rag` 5.3.0

```bash
python3 -m venv /srv/knowledge/venvs/rag
/srv/knowledge/venvs/rag/bin/pip install 'knowledge-rag==5.3.0'
```

Write `/srv/knowledge/rag/config.yaml`:

```yaml
# knowledge-rag configuration: grow-as-you-go local library.
# KNOWLEDGE_RAG_DIR points at this folder (/srv/knowledge/rag).
# Relative paths resolve from this folder.
paths:
  documents_dir: "../docs"        # drop PDFs, Markdown, notes, code here
  data_dir: "../rag-index"        # ChromaDB + FTS index (managed by the server)
  models_cache_dir: "../rag-index/models_cache"
  allow_cloud_sync: false

models:
  embedding:
    model: "BAAI/bge-small-en-v1.5"
    dimensions: 384
    gpu: "false"                  # CPU only: never touch the GPUs used by llama-server
  reranker:
    enabled: true
    model: "Xenova/ms-marco-MiniLM-L-6-v2"

server:
  transport: "streamable-http"    # one warm server shared by all Hermes profiles
  host: "127.0.0.1"
  port: 8179
```

### 4. Pre-warm the models, then run the service offline

The service runs with `HF_HUB_OFFLINE=1`, so the embedding and reranker models must already be in the cache. Download them once, with network access, before installing the unit:

```bash
cd /srv/knowledge/rag
KNOWLEDGE_RAG_DIR=/srv/knowledge/rag /srv/knowledge/venvs/rag/bin/knowledge-rag --transport streamable-http
# wait until the log shows the server listening on 127.0.0.1:8179 and the models loaded, then press Ctrl-C
ls /srv/knowledge/rag-index/models_cache
```

Then install the unit from the template and start it:

```bash
sed "s/@OPERATOR_USER@/<operator-user>/g" templates/knowledge-rag.service.tmpl | sudo tee /etc/systemd/system/knowledge-rag.service > /dev/null
sudo systemctl daemon-reload
sudo systemctl enable --now knowledge-rag.service
systemctl status knowledge-rag.service
ss -ltn | grep 8179        # expect 127.0.0.1:8179 only
```

The unit runs as the operator user with `Nice=5`, `CPUQuota=400%` and `MemoryMax=6G`, and binds to loopback only. After this, new, changed or removed files under `/srv/knowledge/docs/` are picked up by a file watcher within about 10–30 seconds; no restart is needed.

### 5. Cage drop-in: read-only `/srv/knowledge`

The caged unit uses `ProtectSystem=strict` and `ProtectHome=tmpfs`, so `/srv` is read-only inside the cage and paths outside the cage home are not automatically reachable for execution in every layout. The drop-in bind-mounts the library into the cage read-only:

```bash
sudo mkdir -p /etc/systemd/system/<service-name>.service.d
sudo cp templates/srv-knowledge.conf.tmpl /etc/systemd/system/<service-name>.service.d/srv-knowledge.conf
sudo chmod -R a+rX /srv/knowledge
sudo systemctl daemon-reload
sudo systemctl restart <service-name>.service
```

`<service-name>` is `SERVICE_NAME` from `kit.env` (default `hermes-agent`). The drop-in contains only:

```ini
[Service]
ReadOnlyPaths=-/srv/knowledge
```

Profiles that do not run inside the cage (for example a personal profile under the operator's own account) need no drop-in.

### 6. Register the MCP servers in each Hermes profile

Add this block to the profile's `config.yaml` (for the caged profile, `/home/<cage-user>/.hermes/profiles/<profile-name>/config.yaml`; for a personal profile, usually `~/.hermes/config.yaml`). If the file already has an `mcp_servers:` key, add the two entries under it instead of adding the key twice. Back up the file first.

```yaml
# =============================================================================
# Offline knowledge: Kiwix ZIM library via zimi-mcp (stdio, lean 3-tool mode)
# + grow-as-you-go local RAG via knowledge-rag (loopback HTTP).
# =============================================================================
mcp_servers:
  zimi:
    command: /srv/knowledge/venvs/zimi/bin/python
    args: ["/srv/knowledge/venvs/zimi/bin/zimi-mcp", "/srv/knowledge/zims", "--tools", "lean"]
    timeout: 120
    connect_timeout: 60
  knowledge_rag:
    url: http://127.0.0.1:8179/mcp
    timeout: 120
    connect_timeout: 30
    tools:
      include: [search_knowledge, get_document, list_documents, list_categories, search_similar, get_index_stats]
```

The `include` list is a read-only allowlist: the agent can search and read the document library, but indexing, adding, updating or deleting tools that `knowledge-rag` may offer are not exposed to it. Restart the profile's gateway after editing (`sudo systemctl restart <service-name>.service` for the caged profile).

### 7. Optional `AGENTS.md` hint

If the model does not pick the right tool names on its own, append this one line to the workspace `AGENTS.md` that Hermes loads from the session's working directory (`terminal.cwd` in the profile's `config.yaml`; for the caged profile, `<cage home>/workspace/AGENTS.md`). Do not add it only to a profile-level `AGENTS.md` under `~/.hermes/` or `profiles/<profile>/`: Hermes does not load that file as project context unless it is the working directory's `AGENTS.md` (or a symlink to it, as the kit sets up for the caged profile). For a personal or team profile, that means the `AGENTS.md` in the directory the service or session runs in.

```markdown
- Offline knowledge: `mcp__zimi__search`, `mcp__zimi__read`, `mcp__zimi__read_section` (pass `section` as a string) search and read the offline Kiwix library; `mcp__knowledge_rag__search_knowledge` searches the local document library.
```

The note about `section` matters: `read_section` expects the section identifier as a string.

---

## Verification

1. **MCP connection.** As the profile's user (for the caged profile, `sudo -u <cage-user> ...` or from a shell in its context):
   ```bash
   hermes -p <profile-name> mcp test zimi
   hermes -p <profile-name> mcp test knowledge_rag
   ```
   Both should connect and list their tools: `search`, `read`, `read_section` for `zimi`, and only the six allowlisted tools for `knowledge_rag`.
2. **Live lookup.** Ask the agent a question answered by one of your archives, for example "Using the offline library, what does the DevDocs Python entry say about `functools.lru_cache`?" It should call `mcp__zimi__search` and then `read` or `read_section`, and answer from the archive.
3. **Out-of-corpus miss.** Ask about something the library cannot contain, for example a document title you never added to `/srv/knowledge/docs/`. The agent should report that nothing was found rather than inventing content.
4. **Read-only cage boundary.** From inside the caged service's mount namespace, a write to the library must fail:
   ```bash
   pid=$(systemctl show -p MainPID --value <service-name>.service)
   sudo nsenter -t "$pid" -m -- findmnt -no OPTIONS /srv/knowledge     # expect "ro" among the options
   sudo nsenter -t "$pid" -m -- touch /srv/knowledge/.cage_write_test   # expect "Read-only file system"
   ```
   Then confirm `/srv/knowledge/.cage_write_test` does not exist on the host.

### Known quirk: Hermes Desktop "Test" on `zimi`

In Hermes Desktop, clicking **Test** for the `zimi` server under Manage can show an `EndOfStream` error even when `hermes mcp test zimi` and live agent tool calls both work cleanly. Treat the CLI test and a live lookup as the deciding checks.

---

## Rollback

Remove the `mcp_servers` entries (or restore your backup of `config.yaml`), remove the optional `AGENTS.md` line, and remove the drop-in with `sudo rm /etc/systemd/system/<service-name>.service.d/srv-knowledge.conf && sudo systemctl daemon-reload && sudo systemctl restart <service-name>.service`. To stop the RAG server: `sudo systemctl disable --now knowledge-rag.service`. The library in `/srv/knowledge` is left in place.

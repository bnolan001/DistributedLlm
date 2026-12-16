# Windows 11 Heterogeneous AI Cluster (`llama.cpp` RPC) — Setup & Testing Guide

Run one large model across several Windows 11 laptops using `llama.cpp` (`llama-server` on the head, the RPC server on each worker). **Nothing is installed**: no services and no scheduled tasks. You start the head and each worker by running a script (or double-clicking a `.bat`), and Ctrl+C stops it.

**Kit contents (keep these together in one folder per laptop, e.g. `C:\llama-cluster`):**

| File | Used on | Purpose |
| :--- | :--- | :--- |
| `start-head.ps1` / `start-head.bat` | Head (T14) | Creates folders and a default config, then runs the supervisor in the window |
| `watchdog.ps1` | Head | Supervisor launched by `start-head`; must sit next to it |
| `start-worker.ps1` / `start-worker.bat` | Each worker | Runs the RPC server in the window |
| `update-cluster.ps1` | Head | Optional: pushes a new `llama.cpp` build to all nodes |
| `enable-remote-admin.ps1` | Workers | Optional: needed only for remote updates |
| `benchmark_cluster.py` | Head | Throughput and failover tests |

---

## 1. Cluster Architecture & Node Inventory

The cluster pools RAM/VRAM over wired Gigabit Ethernet into one OpenAI-compatible endpoint (`http://127.0.0.1:8080/v1`, model ID `local-cluster`, API key `local-dev`). While `start-head` runs, it watches the workers; if one disappears or returns, it picks the best tier that fits, waits for active generations to finish (up to 60 s), and restarts `llama-server`.

| Role | Laptop | Key Hardware | Static IP | Usable Budget | Binary Variant |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Head / Coordinator** | ThinkPad T14 | Core Ultra 5 238V, 32 GB LPDDR5X-8533, Intel Arc 130V | `192.168.1.50` | **20 GB** | `win-vulkan-x64` |
| **Worker 1 (Capacity)** | ThinkPad T590 | Core i7-8565U, 48 GB DDR4-2400, MX250 (2 GB) | `192.168.1.51` | **38 GB** | `win-cpu-x64` |
| **Worker 2 (Optional)** | Dell / HP Laptop 1 | ~5–6 yrs old, 16 GB RAM, iGPU only | `192.168.1.52` | **9 GB** | `win-cpu-x64` |
| **Worker 3 (Optional)** | Dell / HP Laptop 2 | ~5–6 yrs old, 16 GB RAM, iGPU only | `192.168.1.53` | **9 GB** | `win-cpu-x64` |

**Budgets** are estimates of what each node can give to weights, KV cache and compute buffers after Windows and background apps. They are not measured. The Arc 130V uses shared system memory, so the T14 budget is not extra VRAM. Lower a budget if a node runs out of memory.

### Automatic Model Tiers (`cluster-nodes.json`)

The tier is chosen from the combined budget of online nodes (`minTotalGB` thresholds 0 / 28 / 55 / 66).

| Online Combination | Combined Budget | Active Tier | Recommended GGUF Model |
| :--- | :--- | :--- | :--- |
| **T14 Solo** | **20 GB** | `Tier1-Solo-T14-MoE` | `Qwen3-Coder-30B-A3B-Instruct-Q4_K_M.gguf` (~18.5 GB) |
| **T14 + 1–2 × 16 GB laptops (no T590)** | **29–38 GB** | `Tier2-Partial-32B-Q6` | `Qwen3-32B-Q6_K.gguf` (~26.5 GB) |
| **T14 + T590** | **58 GB** | `Tier3-Dual-70B-Dense` | `Llama-3.3-70B-Instruct-Q4_K_M.gguf` (~42.5 GB) |
| **T14 + T590 + ≥ 1 × 16 GB laptop** | **67–76 GB** | `Tier4-FullCluster-80B-Agent` | `Qwen3-Coder-Next-Q4_K_M.gguf` (~50.0 GB) |

> * You don't need all four `.gguf` files. Tiers whose file is missing are skipped.
> * Tier 2 with a single 16 GB laptop (29 GB pool, 26.5 GB model) is tight once KV cache is added. Reduce `contextSize` if it fails to load.
> * Only the head needs the `.gguf` files. Workers receive tensors over the network.
> * Model filenames/sizes above are the plan's assumptions; confirm them against the model pages before downloading.

### Wired Ethernet
RPC sends activations between nodes for every token, so network latency matters as much as bandwidth.

* **Hardware:** one unmanaged Gigabit (or faster) switch, Cat5e/Cat6 cables, and a wired port on every laptop. For laptops without RJ-45 use a USB 3 Gigabit adapter in a USB 3 port.
* **Topology:** all laptops on the **same switch** (switch connected to your router). Avoid extra hops and powerline adapters.
* **Disable Wi-Fi on cluster laptops** (or put it on a different subnet) so RPC traffic can't use the slower interface.
* **First load:** pushing 20–40 GB of weights over Gigabit (~100 MB/s) takes roughly 4–7 minutes. Workers run with `-c`, caching tensors on local disk, so later loads are faster.
* Treat throughput figures in Test 3 as rough expectations, not guarantees.

---

## 2. Prerequisites

### A. Router: Static IPs
Reserve fixed IPv4 addresses against each laptop's **Ethernet** MAC address (USB adapters have their own MAC):
* T14 `192.168.1.50`, T590 `192.168.1.51`, Laptop 1 `192.168.1.52`, Laptop 2 `192.168.1.53`.

*(If your subnet differs, change `-HeadNodeIp` when starting workers and the IPs in `cluster-nodes.json`.)*

### B. Network Settings (All Laptops)
1. **Settings → Network & internet → Ethernet**: set **Network profile type** to **Private**. Windows often marks new Ethernet connections Public, which blocks the RPC port. (`start-worker.ps1 -SetEthernetPrivate`, run as Administrator, can do this on workers.)
2. Turn off Wi-Fi once Ethernet works.
3. Confirm **1.0 Gbps**: `Get-NetAdapter | Select Name, Status, LinkSpeed`. 100 Mbps means a bad cable, port or adapter. The start scripts print a warning too.
4. USB adapters: turn off USB selective suspend (**Power Options → Change plan settings → Advanced → USB settings**).
5. Stay on AC power. While the start scripts run they keep Windows from sleeping on its own, but they **cannot stop sleep caused by closing the lid**. Keep the lid open, or set **Control Panel → Power Options → Choose what closing the lid does → Do nothing** (plugged in).
6. If Windows blocks a downloaded script, run `Unblock-File .\*.ps1` in the kit folder (the `.bat` files already bypass the execution policy).

### C. Security Model
* The RPC protocol has **no authentication or encryption**. Anyone who can reach a worker's port can use its CPU/RAM. Use it only on a trusted wired home LAN, never on Public networks.
* `start-worker` temporarily allows the RPC port **only from the head IP, on the Private profile, over wired interfaces**, and removes the rule when it exits. This needs Administrator (use the `.bat`, which elevates). Without Administrator no rule is added and Windows may prompt instead.
* `llama-server` listens on `127.0.0.1` and requires the API key `local-dev` (`head.apiKey` in `cluster-nodes.json`). Change it if others use the T14.

### D. Get the llama.cpp Binaries (including `rpc-server`)
The RPC server ships **inside the normal llama.cpp Windows release zips**. There is no separate download.

1. Open the [ggml-org/llama.cpp Releases](https://github.com/ggml-org/llama.cpp/releases) page and pick one build tag `bXXXX` (use the same one on every machine). Under **Assets** download:
   * `llama-bXXXX-bin-win-vulkan-x64.zip` → for the **T14**
   * `llama-bXXXX-bin-win-cpu-x64.zip` → for the **T590 and 16 GB laptops**
2. Extract **all files** from the zip into the `bin` folder (not just the `.exe`; the `.dll` files are required).

What I verified by listing the contents of build `b13358`: both zips contain `ggml-rpc-server.exe` and `ggml-rpc.dll` at the top level, and the Vulkan zip also contains `llama-server.exe`. In this build the RPC server is named **`ggml-rpc-server.exe`**; older builds used `rpc-server.exe`. `start-worker` looks for both names. I could not run the Windows binaries, so run `ggml-rpc-server.exe --help` on a worker to confirm the options (`--host`, `--port`, `--threads`, `--cache`, `--device` appear in the binary).

### E. Python (head only)
Install Python 3.9+ on the T14 for `benchmark_cluster.py`. No extra packages are needed.

---

## 3. Worker Setup (T590 and 16 GB Laptops)

1. Create a folder (e.g. `C:\llama-cluster`) and copy `start-worker.ps1` and `start-worker.bat` into it.
2. Create `C:\llama-cluster\bin` and extract the **CPU** zip there, so `ggml-rpc-server.exe` is in `bin`.
3. Start the worker: double-click **`start-worker.bat`** (accept the Administrator prompt), or in an Administrator PowerShell:
   ```powershell
   cd C:\llama-cluster
   .\start-worker.ps1 -HeadNodeIp 192.168.1.50
   ```
   Useful options: `-Threads N` (see §6), `-BindHost <this laptop's IP>`, `-InterfaceType Any`, `-NoFirewall`, `-SetEthernetPrivate`. For the `.bat`, append options, e.g. `start-worker.bat -Threads 4`.
4. Leave the window open. **Ctrl+C** (or closing the window) stops the worker, removes the temporary firewall rule, and lets Windows sleep again.

Start each worker **before** the head, or at any time while the head runs (the head notices within ~30 s).

### Optional: Remote Updates
`update-cluster.ps1` can copy new binaries to workers over `\\<ip>\C$`. Only if you want that, run once in an Administrator PowerShell on each worker:
```powershell
.\enable-remote-admin.ps1
```
This sets `LocalAccountTokenFilterPolicy=1` and turns on File and Printer Sharing for Private networks, which weakens remote-admin protection. Undo it afterwards with `.\enable-remote-admin.ps1 -Revert`. The same local admin account should exist on each worker, or pass `-WorkerCredential`. Alternatively, skip this and copy the CPU zip contents to each worker by hand.

---

## 4. Head Setup (ThinkPad T14)

1. Create a folder (e.g. `C:\llama-cluster`) and copy `start-head.ps1`, `start-head.bat`, `watchdog.ps1` and `benchmark_cluster.py` into it.
2. Create `bin` and extract the **Vulkan** zip into it (so `llama-server.exe` is in `bin`).
3. Run **`start-head.bat`** (no Administrator needed), or:
   ```powershell
   cd C:\llama-cluster
   .\start-head.ps1
   ```
   The first run creates `bin`, `models`, `logs` and a default `cluster-nodes.json`, prints the wired link speed, and then starts the supervisor. If `llama-server.exe` or a model is missing it waits and tells you what to add.
4. Put at least one `.gguf` in `models\`. Edit `cluster-nodes.json` as needed:
   * Worker IPs/budgets. Workers that aren't running are treated as offline. `"enabled": false` is optional.
   * `modelPath` can be relative to the kit folder (default `models\<file>.gguf`) or absolute.
   * Config changes apply on the next watchdog cycle for workers/tiers; restart `start-head` after changing `head` settings.
5. Stop with **Ctrl+C**. That also stops `llama-server`.

The head starts nothing on its own: if the T14 reboots, run `start-head` again.

### Watch the log
```powershell
Get-Content C:\llama-cluster\logs\watchdog.log -Wait -Tail 20
```
Within ~30 seconds of a worker starting (2 successful probes at 15 s intervals) you should see lines like:
```text
Worker ONLINE: ThinkPad-T590 (192.168.1.51:50052)
Launching Tier3-Dual-70B-Dense (58GB pool) | Model: Llama-3.3-70B-Instruct-Q4_K_M.gguf | RPC: [192.168.1.51:50052] | Split: [20,38]
```
Server output goes to `logs\llama-server.out.log` / `.err.log`.

---

## 5. Testing & Verification Checklist

### Test 1: Reachability (head → workers)
```powershell
Test-NetConnection 192.168.1.51 -Port 50052
```
* **Expected:** `TcpTestSucceeded : True`.
* **If `False`:** is the worker window running; is the worker's Ethernet profile `Private`; are both on the same switch; is the T14 really `192.168.1.50`; was `start-worker` started as Administrator?

### Test 2: Endpoint & Active Model
After loading finishes (about a minute for solo models; roughly 4–7 minutes for the first pooled load over Gigabit):
```powershell
Invoke-RestMethod http://127.0.0.1:8080/health
Invoke-RestMethod http://127.0.0.1:8080/props -Headers @{ Authorization = "Bearer local-dev" } | Select-Object model_path, total_slots
```

### Test 3: Throughput
```powershell
python C:\llama-cluster\benchmark_cluster.py --mode bench --runs 3 --tokens 200
```
* **Rough expectations (unmeasured):** T14 solo (30B-A3B MoE) ~15–22 tok/s; T14 + T590 pooled (70B dense) a few tok/s, limited by the T590's memory bandwidth and per-token network latency. Measure and compare with the solo tier.

### Test 4: Failover & Recovery
1. Start the monitor: `python C:\llama-cluster\benchmark_cluster.py --mode failover --tokens 160` (default `--timeout 600`).
2. After the baseline finishes, **unplug the worker's Ethernet cable** (or press Ctrl+C in its window).
3. After 3 failed probes (~45 s) the log shows `Worker OFFLINE: ...`; the supervisor drains, restarts `llama-server` on the best remaining tier, and the script reports recovery and a post-failover benchmark.
4. Plug the cable back in / restart the worker. After 2 probes (~30 s) the log shows `Worker ONLINE` and the pooled model reloads.

---

## 6. Performance Tuning (Optional)

Change one setting at a time and compare `benchmark_cluster.py --mode bench` results. None of the values below are measured on your hardware.

* **Worker CPU threads:** `start-worker.ps1 -Threads N`. Try the physical core count first (T590: 4 cores) and the thread count too. More threads rarely help when memory bandwidth is the limit.
* **Tensor split:** by default it follows `memoryBudgetGB` (e.g. `20,38`). Add `"splitWeight"` to `head` or any worker to override the ratio, e.g. to give a faster node more layers. It must still fit in memory. The launch line in `watchdog.log` shows the split in use.
* **Head options:** optional `head` keys `threads`, `batchSize` (`-b`) and `ubatchSize` (`-ub`) are passed to `llama-server`.
* **Context size:** `contextSize` 32768 with `--no-mmap` uses a lot of RAM. Lower it (e.g. 16384) if tiers fail to load or the system swaps.
* **Model choice:** MoE models may suit pooled tiers better than dense 70B over RPC.

```json
"head": { "splitWeight": 24, "threads": 6, "batchSize": 2048, "ubatchSize": 512 },
"workers": [
  { "name": "ThinkPad-T590", "ip": "192.168.1.51", "port": 50052, "memoryBudgetGB": 38, "splitWeight": 34, "enabled": true }
]
```
(Fragment only; keep the other existing keys.)

---

## 7. Connecting IDEs & Custom Applications

Use `http://127.0.0.1:8080/v1`, model ID `local-cluster`, API key `local-dev` (the value of `head.apiKey`).

* **Continue (`%USERPROFILE%\.continue\config.yaml`):**
  ```yaml
  models:
    - name: Local ThinkPad Cluster
      provider: openai
      model: local-cluster
      apiBase: http://127.0.0.1:8080/v1
      apiKey: local-dev
  ```
* **Cline (VS Code):** API Provider `OpenAI Compatible`, Base URL `http://127.0.0.1:8080/v1`, API Key `local-dev`, Model ID `local-cluster`.
* **C# (`OpenAI` SDK):**
  ```csharp
  var client = new OpenAI.OpenAIClient(
      new System.ClientModel.ApiKeyCredential("local-dev"),
      new OpenAI.OpenAIClientOptions { Endpoint = new Uri("http://127.0.0.1:8080/v1") }
  ).GetChatClient("local-cluster");
  ```
* **Python (`openai` SDK):**
  ```python
  from openai import OpenAI
  client = OpenAI(base_url="http://127.0.0.1:8080/v1", api_key="local-dev")
  ```

**Other computers on your LAN:** the server listens locally only. To expose it, set `head.bindHost` to the T14's IP, add a Private-profile firewall rule for TCP 8080 limited to the client IPs, and use a strong `apiKey`. Traffic is plain HTTP.

---

## 8. Routine Maintenance & Synchronized Upgrades

Never update `llama.cpp` on only some laptops: mismatched RPC versions between `llama-server` and the RPC server cause connection errors.

**Manual (no remote access needed):** stop everything (Ctrl+C), extract the new Vulkan zip into the head's `bin` and the CPU zip into each worker's `bin` (overwrite), then start workers and the head again.

**Scripted (head pushes to workers):**
1. Copy `update-cluster.ps1` into the head's kit folder. Run `enable-remote-admin.ps1` on the workers first (§3).
2. In an Administrator PowerShell on the head (pin the build you tested):
   ```powershell
   cd C:\llama-cluster
   Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
   .\update-cluster.ps1 -BuildTag "bXXXX"
   ```
   Omit `-BuildTag` for the newest release, or use `-LocalZipDir` with pre-downloaded zips. Use `-WorkerBinPath` if the workers' `bin` folder isn't `C:\llama-cluster\bin`, and `-WorkerCredential (Get-Credential)` if worker admin accounts differ. Downloads are checked against GitHub's SHA-256 when it is provided.
3. The script **starts nothing**: restart each worker (`start-worker`), then the head (`start-head`). Unreachable workers are skipped; re-run later (nodes on the target build are skipped).
4. **Rollback:** the previous head binaries are in `bin.bak`. Restore them and re-run with the earlier `-BuildTag -Force` for workers.
5. Afterwards run `.\enable-remote-admin.ps1 -Revert` on workers.

---

## 9. Troubleshooting Quick Reference

| Symptom | Likely Cause | Resolution |
| :--- | :--- | :--- |
| `start-worker` says `ggml-rpc-server.exe not found` | Zip not extracted into `bin` | Extract all files from the CPU zip into `<folder>\bin`. |
| `llama-server.exe` crashes loading a pooled model | Out of memory on a node | Lower `memoryBudgetGB` by 2 GB for that node, or reduce `contextSize`. Check `llama-server.err.log`. |
| Worker never shows `ONLINE` | Firewall/profile/not Administrator | Run Test 1; start the worker with the `.bat`; confirm Private profile and the same switch. |
| Watchdog flaps `ONLINE` ↔ `OFFLINE` | Bad cable/port, USB adapter suspend, laptop sleeping | Reseat/replace cable, use USB 3 ports, disable USB selective suspend, keep lids open and laptops on AC. |
| Slow even on wired | Link at 100 Mbps, or traffic over Wi-Fi | Check `LinkSpeed`; disable Wi-Fi on all nodes. |
| Tool calls fail to parse in Cline/C# | Missing chat template | `--jinja` is passed; use an instruct-tuned GGUF with embedded chat metadata. |
| `401 Unauthorized` | API key mismatch | Use `head.apiKey` from `cluster-nodes.json`. |
| `[ACCESS DENIED]` in `update-cluster.ps1` | UAC blocks `\\<ip>\C$` | Run `enable-remote-admin.ps1` on that worker, or pass `-WorkerCredential`. |
| Laptop sleeps when lid closes | Lid action not changed | Set "closing the lid" to Do nothing (plugged in). |

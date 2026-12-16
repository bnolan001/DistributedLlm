# DistributedLlm

Run one large language model across Windows 11 laptops over wired Ethernet. The head runs `llama-server.exe`; each worker runs `ggml-rpc-server.exe`. The scripts run manually: no llama.cpp installer, Windows service, or scheduled task is needed. Ollama can stay installed, but quit it during testing to free RAM and GPU memory.

## Windows llama.cpp cluster setup

### Prepare every laptop

1. Connect the head and workers to your router's LAN Ethernet ports. If you need more ports, connect a Gigabit switch to the router and plug the laptops into the switch. Use Cat5e or better cables and a Gigabit Ethernet adapter on any laptop without a wired port. With `Get-NetAdapter | Select-Object Name, Status, LinkSpeed` in PowerShell, check that each Ethernet link is up at 1 Gbps or faster. Turn off Wi-Fi on the cluster laptops once Ethernet works; the router can still serve Wi-Fi to other devices.
2. On each laptop, set **Settings > Network & internet > Ethernet > Network profile type** to **Private** on your trusted LAN. Run `ipconfig /all` and record each Ethernet adapter's IPv4 and MAC address. Reserve those addresses in your router's DHCP settings so they don't change. Use your actual addresses, not the sample `192.168.1.x` addresses, unless they match your network. RPC is unauthenticated and unencrypted: keep Windows Firewall enabled and don't forward the RPC port on the router.
3. Plug the laptops into AC power. Leave their lids open, or set the plugged-in lid action to **Do nothing** if you plan to close them. Make sure the head has disk space for the model and workers have room for the RPC tensor cache.
4. Download or clone this repository onto every laptop. If you downloaded a ZIP, extract it first. Use a writable folder such as `C:\llama-cluster` and keep the `.bat` and `.ps1` files together. The `.bat` launchers use the Windows PowerShell already included with Windows 11; no system-wide execution-policy change is needed. Create a `bin` folder **beside the scripts** on every laptop, for example `C:\llama-cluster\bin`. It isn't a Windows system folder and doesn't need to be on `PATH`.
5. On the official [llama.cpp releases page](https://github.com/ggml-org/llama.cpp/releases), open a release's **Assets** and use the same build tag on every laptop. For Windows x64, the kit's documented layout uses the [Vulkan ZIP on the head](https://github.com/ggml-org/llama.cpp/releases/download/b13358/llama-b13358-bin-win-vulkan-x64.zip) (with a Vulkan-capable GPU and driver) and the [CPU ZIP on workers](https://github.com/ggml-org/llama.cpp/releases/download/b13358/llama-b13358-bin-win-cpu-x64.zip); these example downloads are both build `b13358`. Extract **all** files, including DLLs, directly into `bin`, not into an extra nested folder. From the kit folder, verify that `.\bin\llama-server.exe --help` runs on the head and `.\bin\ggml-rpc-server.exe --help` runs on each worker.

### Prepare the head

1. Keep `watchdog.ps1` beside `start-head.ps1`. Run `start-head.bat` once without Administrator privileges to generate `cluster-nodes.json` and the `models` and `logs` folders. If you're setting up from scratch, the watchdog will wait for a model. After the file is created, press **Ctrl+C** to stop it before editing the config.
2. Download [Qwen3-Coder-30B-A3B-Instruct-Q4_K_M.gguf](https://huggingface.co/ggml-org/Qwen3-Coder-30B-A3B-Instruct-GGUF/blob/main/Qwen3-Coder-30B-A3B-Instruct-Q4_K_M.gguf) and place it in `C:\llama-cluster\models`. This filename matches the first default tier. If your filename or location differs, update that tier's `modelPath`. You don't need the other tier models for this test or a copy of the GGUF on the workers.
3. Edit `cluster-nodes.json`: set each enabled worker's `ip` to its reserved Ethernet IPv4 and leave `port` at `50052` unless you also change it on the worker. Disable or remove unused sample entries. Review `head.memoryBudgetGB` and each worker's `memoryBudgetGB` for the hardware you actually have; the defaults are estimates. Leave the head's `bindHost` at `127.0.0.1` for local testing.

### Prepare and start the workers, then the head

1. On each worker, open PowerShell in the kit folder and run the following, replacing the example with the **head's** Ethernet IPv4:

   ```powershell
   .\start-worker.bat -HeadNodeIp 192.168.1.50
   ```

   Accept the Administrator prompt so the worker can create a temporary firewall rule for TCP port `50052` from the head IP only, on the Private wired network. If you use a custom port, pass `-RpcPort` and match it in the head config. No model or Python installation is needed on workers.
2. From the head, run `Test-NetConnection 192.168.1.51 -Port 50052` for each running worker, substituting its Ethernet IP and configured port. Once `TcpTestSucceeded` is `True` on each, start `start-head.bat`. Check `logs\watchdog.log` for the workers coming online and the model launching with RPC endpoints listed.

See the [Windows multi-laptop setup and testing guide](windows_11_multi_laptop_ai_cluster_setup_testing_guide.md) for troubleshooting and benchmarks. Python 3.9+ on the head is needed only for `benchmark_cluster.py`; remote administration is only for optional synchronized updates.

# DistributedLlm
System to run Large Language Models across multiple, networked computers.

## Windows llama.cpp cluster setup

Follow the [Windows multi-laptop setup and testing guide](windows_11_multi_laptop_ai_cluster_setup_testing_guide.md).

Download the Windows llama.cpp binaries from the official [llama.cpp releases](https://github.com/ggml-org/llama.cpp/releases) page. Under the latest release's **Assets**, choose a Windows ZIP such as `llama-<build>-bin-win-cpu-x64.zip`; choose the Vulkan ZIP only if you intend to use its Vulkan build. Use the same release/build on every laptop, extract the entire ZIP (including DLLs) into that laptop's `bin` folder, and do not run an installer. The head uses `llama-server.exe`; workers use `ggml-rpc-server.exe`.

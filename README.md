# Video watermarking with FFmpeg

Use `watermark.sh` on Linux or macOS, or `watermark.ps1` on Windows, to overlay the included `watermark.png` on a video, 20 pixels from the bottom and right edges, and write an H.264 MP4. You can run several encodes of the same video in parallel to compare speeds.

## Linux setup (Ubuntu and Debian)

Install the latest FFmpeg version available in your configured apt repositories. The package includes `ffprobe`.

```sh
sudo apt update && sudo apt install ffmpeg
```

For optional hardware encoding on a GPU supported by Mesa, install the VA-API drivers and check the device the script uses.

```sh
sudo apt install vainfo mesa-va-drivers
sudo usermod -aG render "$(id -un)"
vainfo --display drm --device /dev/dri/renderD128
```

Look for an H.264 profile with an encoding entry point such as `VAEntrypointEncSlice`.

### If `vainfo` fails to open the device

On the Linux machine where you run FFmpeg, list the GPU devices and your current groups.

```sh
ls -l /dev/dri
id -nG
```

- **No `renderD*` device appears.** Check that the kernel driver for the GPU is loaded. In a VM or container, check that the host exposes the GPU to the guest. You can run `./watermark.sh 1 sw` while hardware encoding is unavailable.
- **A different render node appears.** Try `vainfo` with the listed path. If it supports H.264 encoding, select it for the script with `export VAAPI_DEVICE=/dev/dri/renderD129`, substituting your device path.
- **`renderD128` exists.** Check whether your account has read and write access. For example, if the device grants `rw` to the `render` group and `id -nG` omits it, run `sudo usermod -aG render "$(id -un)"`, log out and back in, then retry `vainfo`.

## macOS setup

Install [Homebrew](https://brew.sh/) if needed. For `sw` or `hw`, install the standard FFmpeg build and check for the VideoToolbox H.264 encoder.

```sh
brew install ffmpeg
ffmpeg -hide_banner -encoders | grep h264_videotoolbox
```

Software encoding is the default. The `hw` mode blends on the CPU and encodes H.264 with VideoToolbox.

For all three modes, install Homebrew's full FFmpeg build and MoltenVK, which runs Vulkan on Metal. Put the full build first on your shell's `PATH` and select the MoltenVK driver. [Homebrew ffmpeg-full](https://formulae.brew.sh/formula/ffmpeg-full) · [Homebrew MoltenVK](https://formulae.brew.sh/formula/molten-vk)

```sh
brew install ffmpeg-full molten-vk
export PATH="$(brew --prefix ffmpeg-full)/bin:$PATH"
export VK_DRIVER_FILES="$(brew --prefix molten-vk)/etc/vulkan/icd.d/MoltenVK_icd.json"
ffmpeg -hide_banner -filters | grep -w overlay_vulkan
```

With a video in `source/`, run `./watermark.sh 1 hwo`. The script checks the Vulkan overlay and the VideoToolbox hardware encoder together before starting the timed job.

## Windows setup

Open PowerShell 5.1 or later and install FFmpeg with WinGet. The package includes `ffmpeg` and `ffprobe`. [FFmpeg builds for Windows](https://www.gyan.dev/ffmpeg/builds/)

```powershell
winget install --id Gyan.FFmpeg --exact --source winget
```

Open a new PowerShell window in the repository folder. Check the installation, download the sample to `source/output.mp4`, and run one software encode.

```powershell
ffmpeg -version
ffprobe -version
.\watermark.ps1 setup
.\watermark.ps1 1
```

Open `output/concurrency-1-sw/watermarked-job1.mp4` to see the result. To use your own video, place it in an empty `source/` directory and skip `setup`.

For hardware encoding, check that FFmpeg lists the Windows Media Foundation H.264 encoder, then try one job.

```powershell
ffmpeg -hide_banner -encoders | Select-String h264_mf
.\watermark.ps1 1 hw
```

Hardware mode requires a compatible GPU and driver. If the hardware encoder is unavailable, run `.\watermark.ps1 1 sw`. The PowerShell script runs natively on Windows and measures memory directly.

## GPU watermark overlay

Use `hwo` (hardware overlay) to blend the PNG and encode H.264 on the GPU. The script selects an FFmpeg filter for the machine and checks it with a one-frame encode before starting the measured jobs. Video decoding runs on the CPU.

| GPU | Overlay filter and encoder | Requirements |
| --- | --- | --- |
| AMD Radeon | `overlay_vaapi` + `h264_vaapi` | A VA-API driver with alpha blending and H.264 encoding. On Linux, use FFmpeg 6.0+. On Windows, use FFmpeg 7.0+ built with Win32 VA-API and a compatible VA-API driver. [VA-API on Windows](https://devblogs.microsoft.com/directx/video-acceleration-api-va-api-now-available-on-windows/) |
| NVIDIA | `overlay_cuda` + `h264_nvenc` | Linux or Windows with FFmpeg 5.1+ built with both components, an NVENC-capable GPU, and its driver. |
| Metal-capable Mac GPU | `overlay_vulkan` + `h264_videotoolbox` | MoltenVK, FFmpeg with the Vulkan overlay filter, and hardware H.264 encoding. After blending, FFmpeg downloads the frame and converts it to NV12 for VideoToolbox. |

On a mixed-GPU Linux or Windows PC, `hwo` tries Radeon first, then NVIDIA. Linux also tries other accessible VA-API render nodes. To pin a Linux run to one VA-API device, set `VAAPI_DEVICE` to its render-node path. On macOS, `hwo` uses Vulkan device 0.

On Linux or macOS, the first command encodes the full video once with hardware overlay. The second compares all three modes on the same one-minute clip.

```sh
./watermark.sh 1 hwo
./watermark.sh fast
```

On Windows, use `.\watermark.ps1 1 hwo` for the single encode or `.\watermark.ps1 fast` for the comparison. A single run writes `output/concurrency-1-hwo/watermarked-job1.mp4`. The terminal and `results.log` show which filter and encoder were used.

## Benchmark encoding speed

With an empty `source/` directory, use `setup` to download the sample. Run `fast` to benchmark the first minute or `test` to benchmark the full video.

```sh
./watermark.sh setup
./watermark.sh fast
./watermark.sh test
```

`fast` runs nine configurations. It benchmarks `sw` at 1, 2, and 3 concurrent jobs, then repeats those counts for `hw` and then `hwo`. For the full video, `test` defaults to `sw` and `hw`. To choose modes for a full benchmark, list them in order, for example `./watermark.sh test hw hwo`.

Both commands print each result as it finishes and repeat the results at the end. If a mode is unavailable or an encode fails, the benchmark marks the affected configurations as failed, continues through the remaining runs, and exits with a nonzero status.

| Linux or macOS | Windows PowerShell | Input | Where to find results |
| --- | --- | --- | --- |
| `./watermark.sh fast` | `.\watermark.ps1 fast` | First minute of the video, or the whole video if shorter | Tables appear in the terminal. The temporary clip, encodes, and logs are removed on exit. |
| `./watermark.sh test` | `.\watermark.ps1 test` | Full video | Tables appear in the terminal. Videos and logs for each configuration are saved under `output/`. |

Both commands select the first regular file matched by `source/*`, using the same rule as a single encode.

### Read the results

The table identifies the CPU for software runs or the detected GPU models for hardware runs. Each numbered column represents one encode. A **Speed** of `2x` means that job processed two seconds of video per second of elapsed time. On Windows, **memory (MiB)** is the highest peak working set observed while the FFmpeg job was running. On Linux and macOS, Python 3 records the process's peak resident memory. The table shows `N/A` when a measurement is unavailable.

Single runs and full benchmarks save a table and per-job exit codes in `output/concurrency-<job-count>-<mode>/results.log`, alongside the MP4s and per-job logs. Repeating the same job count and mode overwrites those files. Use `./watermark.sh clean` or `.\watermark.ps1 clean` to delete everything under `output/` except `.gitkeep`. Run `./watermark.sh --help` or `.\watermark.ps1 --help` for the full command list.

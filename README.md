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
- **A different render node appears.** Try `vainfo` with the listed path. If it reports H.264 encoding support, set `vaapi_device` in the Linux hardware branch of `watermark.sh` to that path.
- **`renderD128` exists.** Check whether your account has read and write access. For example, if the device grants `rw` to the `render` group and `id -nG` omits it, run `sudo usermod -aG render "$(id -un)"`, log out and back in, then retry `vainfo`.

## macOS setup

Install [Homebrew](https://brew.sh/) if needed, then install FFmpeg and check that it includes the VideoToolbox H.264 encoder.

```sh
brew install ffmpeg
ffmpeg -hide_banner -encoders | grep h264_videotoolbox
```

Software encoding is the default. On a Mac with hardware H.264 encoding, the script uses Apple's VideoToolbox when you select `hw`.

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

## Benchmark encoding speed

With an empty `source/` directory, use `setup` to download the sample. Run `fast` to benchmark the first minute or `test` to benchmark the full video.

```sh
./watermark.sh setup
./watermark.sh fast
./watermark.sh test
```

Each benchmark runs software encoding at 1, 2, and 3 concurrent jobs, then repeats those job counts with hardware encoding. It prints a table after each configuration and repeats all six tables in the same order at the end. If a configuration fails, the benchmark marks it as failed, continues with the remaining runs, and exits with a nonzero status.

| Linux or macOS | Windows PowerShell | Input | Where to find results |
| --- | --- | --- | --- |
| `./watermark.sh fast` | `.\watermark.ps1 fast` | First minute of the video, or the whole video if shorter | Tables appear in the terminal. The temporary clip, encodes, and logs are removed on exit. |
| `./watermark.sh test` | `.\watermark.ps1 test` | Full video | Tables appear in the terminal. Videos and logs for all six configurations are saved under `output/`. |

Both commands select the first regular file matched by `source/*`, using the same rule as a single encode.

### Read the results

The table identifies the CPU for software runs or the detected GPU models for hardware runs. Each numbered column represents one encode. A **Speed** of `2x` means that job processed two seconds of video per second of elapsed time. On Windows, **memory (MiB)** is the highest peak working set observed while the FFmpeg job was running. On Linux and macOS, Python 3 records the process's peak resident memory. The table shows `N/A` when a measurement is unavailable.

Single runs and full benchmarks save a table and per-job exit codes in `output/concurrency-<job-count>-<mode>/results.log`, alongside the MP4s and per-job logs. Repeating the same job count and mode overwrites those files. Use `./watermark.sh clean` or `.\watermark.ps1 clean` to delete everything under `output/` except `.gitkeep`. Run `./watermark.sh --help` or `.\watermark.ps1 --help` for the full command list.

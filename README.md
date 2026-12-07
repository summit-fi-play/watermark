# Video watermarking with FFmpeg

`watermark.sh` overlays the included `watermark.png` on a video, 20 pixels from the bottom and right edges, and writes an H.264 MP4. You can run several encodes of the same video in parallel to compare speeds.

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


## Benchmark encoding speed

With an empty `source/` directory, run these commands to download the sample and benchmark its first minute.

```sh
./watermark.sh setup
./watermark.sh fast
./watermark.sh test
```

Each benchmark runs software encoding at 1, 2, and 3 concurrent jobs, then repeats those job counts with hardware encoding. It prints a table after each configuration and repeats all six tables in the same order at the end. If a configuration fails, the benchmark marks it as failed, continues with the remaining runs, and exits with a nonzero status.

| Command | Input | Where to find results |
| --- | --- | --- |
| `./watermark.sh fast` | First minute of the video, or the whole video if shorter | Tables appear in the terminal. The temporary clip, encodes, and logs are removed on exit. |
| `./watermark.sh test` | Full video | Tables appear in the terminal. Videos and logs for all six configurations are saved under `output/`. |

Both commands select the first regular file matched by `source/*`, using the same rule as a single encode.

### Read the results

The table identifies the CPU for software runs or the GPU for hardware runs. Each numbered column represents one encode. A **Speed** of `2x` means that job processed two seconds of video per second of elapsed time. **memory (MiB)** is the peak resident memory of that job's FFmpeg process. This measurement requires Python 3. Without it, the table shows `N/A` for memory.

Single runs and full benchmarks save a table and per-job exit codes in `output/concurrency-<job-count>-<mode>/results.log`, alongside the MP4s and per-job logs. Repeating the same job count and mode overwrites those files. Use `./watermark.sh clean` to delete everything under `output/` except `.gitkeep`. Run `./watermark.sh --help` for the full command list.

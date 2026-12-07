"""Run one FFmpeg job and write its peak resident memory in MiB to stdout."""

import os
import resource
import subprocess
import sys


def main():
    # macOS can strip DYLD_* when launching system Python. Restore it for FFmpeg.
    if sys.platform == "darwin" and "WATERMARK_VULKAN_DYLD_PATH" in os.environ:
        os.environ["DYLD_FALLBACK_LIBRARY_PATH"] = os.environ["WATERMARK_VULKAN_DYLD_PATH"]
    try:
        job = subprocess.run(["ffmpeg", *sys.argv[1:]], stdout=sys.stderr)
    except (FileNotFoundError, PermissionError) as error:
        print(f"ffmpeg: {error.strerror}", file=sys.stderr)
        return 127 if isinstance(error, FileNotFoundError) else 126
    # This worker starts exactly one child, so its child peak belongs to this job.
    peak = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
    units_per_mib = 1024 * 1024 if sys.platform == "darwin" else 1024
    print(f"{peak / units_per_mib:.1f}" if peak > 0 else "N/A")
    return job.returncode if job.returncode >= 0 else 128 - job.returncode


if __name__ == "__main__":
    sys.exit(main())

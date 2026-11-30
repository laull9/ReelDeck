"""Generate a marked 4K60 pair for visible handoff and audio-tail tests."""

import argparse
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory


PROFILES = {
    'h264': ('libx264', 'yuv420p', ['-x264-params', 'scenecut=0']),
    'hevc': (
        'libx265',
        'yuv420p10le',
        ['-tag:v', 'hvc1', '-x265-params', 'pools=4:frame-threads=2:log-level=error:scenecut=0'],
    ),
}
CLIPS = (('A', 'red', 400), ('B', 'blue', 650))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--codec', choices=PROFILES, default='hevc')
    parser.add_argument('--seconds', type=int, default=75)
    parser.add_argument(
        '--output',
        type=Path,
        default=Path(__file__).resolve().parents[1] / 'build' / 'handoff-stress',
    )
    args = parser.parse_args()
    if args.seconds < 1:
        parser.error('--seconds must be positive')
    codec, pixel_format, options = PROFILES[args.codec]
    folder = args.output / args.codec
    names = [f'{label}-{hz}Hz.mp4' for label, _, hz in CLIPS]
    if any((folder / name).exists() for name in names):
        parser.error(f'fixtures already exist in {folder}; use another --output')
    folder.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory(prefix='reeldeck-handoff-', dir=folder.parent) as staging:
        for (label, color, hz), name in zip(CLIPS, names):
            overlay = (
                f'drawbox=x=64:y=64:w=900:h=144:color={color}:t=fill,'
                rf"drawtext=text='{label}   %{{pts\:hms}}':"
                'x=96:y=92:fontsize=86:fontcolor=white'
            )
            subprocess.run(
                [
                    'ffmpeg', '-hide_banner', '-loglevel', 'error',
                    '-f', 'lavfi', '-i', f'testsrc2=size=3840x2160:rate=60:duration={args.seconds}',
                    '-f', 'lavfi', '-i', f'sine=frequency={hz}:sample_rate=48000:duration={args.seconds}',
                    '-vf', overlay, '-c:v', codec, '-pix_fmt', pixel_format,
                    '-preset', 'ultrafast', '-crf', '20', '-g', '240',
                    '-threads', '4', *options, '-c:a', 'aac',
                    '-movflags', '+faststart', str(Path(staging) / name),
                ],
                check=True,
            )
        for name in names:
            (Path(staging) / name).rename(folder / name)
    print(f'Generated handoff fixtures: {folder}')


if __name__ == '__main__':
    main()

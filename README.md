# F256K2 MMU-window video player

Full-motion video with MP3 sound for the Foenix **F256K2 / Jr2 (Core2x)**,
in bare-metal 65C816 assembly. It needs the **25 MHz SD core**.

| Preset | Picture | fps | Measured frame load |
|---|---|---|---|
| `--hires` | 320x176 | 12 | 4.37 of 5 ticks, 0 late, 0 audio underruns |
| `--lores` | 320x132 | 15 | 3.56 of 4 ticks, 0 late, 0 audio underruns |

```sh
cd src/apps/video
python3 tools/convert.py CLIP.mp4 --hires  # or --lores; copy CLIP.vid to the SD root
cd build && ./build.sh && ./deploy.sh /dev/ttyUSB2
```

Everything else is in [`src/apps/video/README.md`](src/apps/video/README.md).

## License

MIT: see [`LICENSE`](LICENSE).
`src/apps/video/docs/K2-DP-WINDOW-READER.md` is ahenry3068's proposal,
included with credit.

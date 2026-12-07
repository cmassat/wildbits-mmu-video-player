# tools

Scripts shared by everything in this repo, so that logic with a **measured
constant in it** exists exactly once.

| Script | Purpose |
|---|---|
| `fnx_lib.sh` | Sourced by both: paths, guards, and the copy engine |
| `fnx_install.sh` | Copy an app and its media to the SD card, then leave flash booted |
| `fnx_deploy.sh` | Upload a PGZ into RAM and run it; installs nothing |
| `convert.py` | Turn a video clip into a `.vid` for the player (`--hires` or `--lores`) |
| `check_vid.py` | Read a `.vid` the way the player does; `convert.py` runs it on every file |

## Why these are shared rather than copied

Each app and each e2e test carries its own `build.sh` and `deploy.sh`, and that
duplication is fine: they are a handful of lines with nothing tunable in them.

`fnx_lib.sh` is different. Its copy delays were derived from hardware
measurement, and the write-rate figure it assumes is **one measurement from one
card**. When that turns out to be wrong — and it probably will — it must be
fixed in one place, not in every app generated from a template. That is also
why there is no script here that *writes* a `deploy.sh`: a generator copies the
constant into N files and puts them out of step the moment one is edited.

`fnx_deploy.sh` has no tuned constant, and was shared for a second reason.
Twenty copies of `../../../../../../FoenixMgr/...` is a trap — move a script
one directory and it breaks silently. And the twenty copies had already
drifted: each one's `--copy` line was commented out by hand to stop it
re-staging a fixture that was already on the card, which left the
documentation claiming they copied fixtures automatically when none of them
did. `--copy` is now a flag, so there is nothing to comment out.

## Calling them

An app's `build/install.sh` is a thin wrapper:

```sh
#!/bin/sh
set -eu
cd "$(dirname "$0")"
exec ../../../../tools/fnx_install.sh \
    --pgz video.pgz \
    --src ../main.asm \
    --src ../keyboard.asm \
    "$@"
```

The wrapper's `cd` is load-bearing: `fnx_install.sh` deliberately does not
`cd`, so relative paths resolve against the app's `build/` directory. The
script finds the repo root from its own location instead, which is why callers
no longer count `../../../../../../` levels to reach FoenixMgr.

| Flag | Meaning |
|---|---|
| `--pgz FILE` | the binary to install (required) |
| `--src FILE` | a source the binary must be newer than; repeatable |

Anything after those is passed through: an optional `/dev/...` port, then extra
files to copy.

A `build/deploy.sh` looks the same but calls `fnx_deploy.sh`, and declares any
data files the program needs:

```sh
exec ../../../../tools/fnx_deploy.sh \
    --pgz vs1053b_play_paced.pgz \
    --src ../main.asm \
    --fixture ../../../../Media/mp3/bitchin.wav \
    "$@"
```

| Flag | Meaning |
|---|---|
| `--pgz FILE` | the binary to run (required) |
| `--src FILE` | a source the binary must be newer than; repeatable |
| `--fixture FILE` | a data file the program needs on the card; repeatable |

Fixtures are **not** copied by default — they usually already live on the card,
and re-staging 241 KB before every run is slow. `./deploy.sh --copy` stages
them first, using the same measured timing as an install. Without `--copy` the
fixture is still checked for existence locally, which catches never having
fetched it at all.

## Environment

| Variable | Default | |
|---|---|---|
| `FNXMGR_PATH` | `<root>/../../FoenixMgr/FoenixMgr/fnxmgr.py` | |
| `FNXMGR_CONFIG_DIR` | `<root>/build` | holds `foenixmgr.ini` |
| `FNXMGR_COPY_SETTLE_SECONDS` | `4` | fixed wait per file |
| `FNXMGR_COPY_RATE` | `4096` | assumed firmware write rate, B/s |

Lower `FNXMGR_COPY_RATE` to wait longer; `1024` quadruples every wait. Raise it
to trade certainty for speed. The reasoning behind all of it is in the script's
header comment — read that before touching any timing.

## fnx_copy.sh

Copies files to the SD-card root and does nothing else, then prints how long
the firmware needs to finish writing the last one. Use it to put a test's
fixture on the card, wait, then run the test's `deploy.sh` without `--copy`.

`deploy.sh --copy` is unsafe for the last (or only) file: `fnx_copy_files`
gives the last file no settle time because, in `install.sh`, nothing follows
it. In `deploy.sh` the PGZ upload follows at once and halts the CPU
mid-write.

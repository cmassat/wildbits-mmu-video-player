# build

Build and run the player from here:

```sh
./build.sh                       # video.pgz, with the file menu
./build.sh play NAME.vid         # NAME.pgz: skips the menu, plays NAME.vid
./deploy.sh /dev/ttyUSB2         # upload video.pgz into RAM and run it
PGZ=NAME.pgz ./deploy.sh /dev/ttyUSB2
```

The `.pgz`, `.lst` and `.map` land in this folder. To run a player from the
SD card instead, copy its `.pgz` and the `.vid` to the card's root.

`foenixmgr.ini` is the FoenixMgr config every `deploy.sh` in this repo uses,
the e2e tests' included. Its `port=` line is a stale macOS device name, which
is why every script passes `--port` explicitly.

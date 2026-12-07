# Shared FoenixMgr configuration

`foenixmgr.ini` is the FoenixMgr config every `deploy.sh` in this repo points
at, via `FOENIXMGR=<dir>` — both the e2e tests and the apps under
`src/apps/`. Its `port=` line is a stale macOS device name, which is why every
script passes `--port` explicitly instead.

There is no build script here any more. Each app and each test builds from its
own `build/` directory:

```sh
cd src/apps/video/build && ./build.sh && ./deploy.sh /dev/ttyUSB2
cd tests/e2e/sd_window/build && ./build.sh && ./deploy.sh /dev/ttyUSB2
```

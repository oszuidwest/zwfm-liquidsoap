# zwfm-liquidsoap

[![CI](https://github.com/oszuidwest/zwfm-liquidsoap/actions/workflows/ci.yml/badge.svg)](https://github.com/oszuidwest/zwfm-liquidsoap/actions/workflows/ci.yml)
[![Docker Image](https://github.com/oszuidwest/zwfm-liquidsoap/actions/workflows/docker.yml/badge.svg)](https://github.com/oszuidwest/zwfm-liquidsoap/actions/workflows/docker.yml)

A [Liquidsoap](https://www.liquidsoap.info)-based broadcast audio system for [ZuidWest FM](https://www.zuidwestfm.nl/), [Radio Rucphen](https://www.rucphenrtv.nl/), and [BredaNu](https://www.bredanu.nl/).

- Two encrypted SRT studio inputs with automatic failover on silence
- Icecast, HLS, DAB+, and MicroMPX outputs
- Optional StereoTool processing
- One Docker container for AMD64 and ARM64

```mermaid
%%{init: {"layout": "dagre"}}%%
flowchart LR
    subgraph inputs [" Inputs "]
        SRT1["SRT INPUT 1"]; SRT2["SRT INPUT 2"]; FALLBACK["FALLBACK"]
    end
    LIQUIDSOAP["LIQUIDSOAP"]
    subgraph outputs [" Outputs "]
        MICROMPX["MICROMPX"]; ICECAST["ICECAST"]; DME["DME"]; ODR["ODR-AUDIOENC"]; HLS["HLS"]; BUNNY["BUNNY CDN"]
    end
    subgraph metadata [" Metadata "]
        ZWFM["ZWFM-METADATA"]; PADENC["ODR-PADENC"]
    end
    SRT1 & SRT2 & FALLBACK --> LIQUIDSOAP
    LIQUIDSOAP --> MICROMPX & ICECAST & DME & ODR & HLS
    HLS --> BUNNY
    ZWFM -->|POST /metadata| LIQUIDSOAP
    ZWFM -->|DL Plus| PADENC
    ODR <-->|PAD| PADENC
    ZWFM -->|StereoTool API| MICROMPX
    LIQUIDSOAP -. stream metadata .-> ICECAST
    LIQUIDSOAP -. timed ID3 .-> HLS
    classDef audio fill:#2196F3,stroke:#1565C0,color:#fff
    classDef meta fill:#E91E8A,stroke:#AD1457,color:#fff
    class SRT1,SRT2,FALLBACK,LIQUIDSOAP,MICROMPX,ICECAST,DME,ODR,HLS,BUNNY audio
    class ZWFM,PADENC meta
    style metadata fill:#FFF0F6,stroke:#E91E8A,stroke-width:2px
    linkStyle 9,10,11,12,13,14 stroke:#E91E8A,stroke-width:2px
```

Blue lines carry audio. Pink lines carry now-playing metadata from zwfm-metadata. The dashed lines show where Liquidsoap passes that metadata on, as ICY updates to Icecast and as timed ID3 in HLS. Liquidsoap does not create metadata itself.

## Architecture

Liquidsoap selects the source in this order: Studio A, Studio B, emergency audio file. A studio leaves the chain when it is silent or when its SRT connection closes, and returns when it delivers continuous audio again. In automatic mode, if A becomes ready while B is on air, B stays on air until a fresh check after alignment measures less than 1 ms of offset. A takes over after 2 minutes even without a match, or immediately if B drops. Either case can cause a jump.

| Variable                 | Default | Meaning                                       |
| ------------------------ | ------- | --------------------------------------------- |
| `SILENCE_THRESHOLD`      | `-40.0` | Audio below this level (dB) counts as silence |
| `SILENCE_SWITCH_SECONDS` | `15.0`  | Seconds of silence before a studio leaves     |
| `AUDIO_VALID_SECONDS`    | `15.0`  | Seconds of audio before a studio returns      |

`EMERGENCY_AUDIO_PATH` must point to an audio file that Liquidsoap can decode. If the file is not usable, Liquidsoap stops during startup. Set `EMERGENCY_ALLOW_BLANK=true` to allow silence instead, for development and tests only.

When silence detection is disabled, a silent studio stays available as long as it is connected. Failover on disconnect still works. In this mode, the emergency source outputs silence.

### Studio inputs

- Studio A listens on UDP `8888` and Studio B on UDP `9999` (`SRT_PORT_PRIMARY` and `SRT_PORT_SECONDARY`). The listeners enforce encryption, so every SRT caller must use `SRT_PASSPHRASE`. Each input prebuffers 1 second. On air, playback adjusts by up to 500 ppm to bring the buffer back to 1 second. Only the standby input shifts its delay for alignment, by up to 100 ms per second within a target range of 0.5 to 2 seconds. When a studio leaves the air, its new standby target starts at its filtered fill to preserve alignment. A standby buffer more than 0.25 seconds above target is trimmed. With no other studio on air, an input is trimmed only above 2.25 seconds. These emergency skips can be audible.
- The standby input follows the on-air rate with a correction for sender clock drift. The correction survives outages and is updated from matches at least 30 seconds apart with no gap or trim between them. It controls its own fill if its filtered level leaves the 0.5 to 2 second range or 88 seconds pass since the last match or gap, whichever was later. A background task polls every half second and normally checks alignment every 25 seconds. It retries on fresh audio while A waits to return. During the 88-second follow window it retries failed checks and checks more often until it has estimated clock drift at least twice and the latest adjustment is less than 40 ppm (1 ms over 25 seconds). For up to 25 seconds after a move, it also rechecks unconfirmed alignment on fresh audio when the narrow search applies. It compares 3 seconds of frame levels over a ±1 second search range, narrowing to ±300 ms once close. A gap, trim or shift requires fresh audio. Uncertain matches cannot confirm alignment. For the studio side, see [zwfm-encoder](https://github.com/oszuidwest/zwfm-encoder).

### Audio routing

Whether this container needs StereoTool depends on the studio. A studio with its own audio processor, such as an Optimod, delivers processed audio, so StereoTool only has to generate MicroMPX. A studio without one delivers an unprocessed signal, and StereoTool then processes the audio for every output.

| Station       | Icecast, DAB+, and HLS | Other outputs                                      |
| ------------- | ---------------------- | -------------------------------------------------- |
| ZuidWest      | Studio audio           | StereoTool generates MicroMPX                      |
| Radio Rucphen | Studio audio           | Two DME Icecast outputs; no StereoTool             |
| BredaNu       | StereoTool output      | Two DME Icecast outputs; StereoTool emits MicroMPX |

Each Icecast, DAB+, and HLS output runs on its own clock with a buffered safe source, so a failing optional output does not stop the program audio. Icecast, Bunny, DME, ODR-DabMux, ODR-PadEnc, and zwfm-metadata run outside the container.

### Related projects

| Project                                                             | Purpose                                                                            |
| ------------------------------------------------------------------- | ---------------------------------------------------------------------------------- |
| [zwfm-encoder](https://github.com/oszuidwest/zwfm-encoder)         | SRT studio encoder for Raspberry Pi                                                |
| [rpi-umpx-decoder](https://github.com/oszuidwest/rpi-umpx-decoder) | MicroMPX receiver for Raspberry Pi                                                 |
| [zwfm-metadata](https://github.com/oszuidwest/zwfm-metadata)       | Now-playing metadata router                                                        |
| [zwfm-odrbuilds](https://github.com/oszuidwest/zwfm-odrbuilds)     | Prebuilt ODR-AudioEnc, ODR-PadEnc, and ODR-DabMux binaries used by the Dockerfile |

## Installation

Requirements:

- A 64-bit Debian-based host on AMD64 or ARM64. Debian 13 and Ubuntu 24.04 are recommended.
- Root access
- Docker with Docker Compose, `curl`, and `dpkg`

The installer installs `socat` and `unzip`, downloads the configuration of the selected station and the emergency audio file, installs the StereoTool plugin, and writes everything to `/opt/liquidsoap`:

```bash
sudo /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/oszuidwest/zwfm-liquidsoap/main/install.sh)"
```

The installer creates `/opt/liquidsoap/.env` from the template of the selected station. Replace every placeholder before you start the container:

```bash
cd /opt/liquidsoap
nano .env
docker compose up -d
docker compose logs -f
```

`docker compose down` stops the broadcast. Use it only during a planned outage. For configuration changes, `docker compose up -d` is normally enough.

The deployment uses these paths under `/opt/liquidsoap`:

| Path                     | Purpose                                                       |
| ------------------------ | ------------------------------------------------------------- |
| `.env`                   | Secrets and station configuration                             |
| `docker-compose.yml`     | Container, published ports, mounts, and HLS tmpfs             |
| `scripts/radio.liq`      | Entry point of the selected station                           |
| `scripts/lib/`           | Shared source, output, API, and monitoring modules            |
| `audio/fallback.ogg`     | Emergency audio file                                          |
| `stereotool/`            | StereoTool plugin, license state, and processor configuration |
| `socket/liquidsoap.sock` | Control socket                                                |

Keep `HLS_DIR=/hls` and the default `SERVER_SOCKET_PATH` with the provided Compose file, so that HLS uses its own tmpfs mount and the control socket is available at `/opt/liquidsoap/socket` on the host.

The installer also sets the timezone to `Europe/Amsterdam`, enables time synchronization, and limits the journal size. It can set the CPU frequency governor to `performance`, stored in `/etc/tmpfiles.d/cpu-performance.conf`. Remove that file and reboot to restore the host default. StereoTool only deletes its own logs once they exceed 4 GB, so the installer adds `/etc/tmpfiles.d/stereotool-logs.conf`, and the daily `systemd-tmpfiles` cleanup then deletes logs in `stereotool/.st_plugin.so.log` that have not been written to for 30 days.

## Configuration

[.env.example](.env.example) documents every variable with its default. Station templates: [ZuidWest](.env.zuidwest.example), [Radio Rucphen](.env.rucphen.example), and [BredaNu](.env.bredanu.example).

Every station needs these variables. Liquidsoap fails at start when one of them is missing.

| Variable                  | Purpose                                     |
| ------------------------- | ------------------------------------------- |
| `STATION_ID`              | Lowercase station identifier                |
| `STATION_NAME`            | Public station name                         |
| `ICECAST_HOST`            | Icecast server                              |
| `ICECAST_PORT`            | Icecast source port                         |
| `ICECAST_SOURCE_PASSWORD` | Icecast source password                     |
| `SRT_PASSPHRASE`          | Encryption passphrase for the studio inputs |

Radio Rucphen and BredaNu also need the `DME_PRIMARY_*` and `DME_SECONDARY_*` variables and `DME_MOUNT_POINT`. An optional feature is enabled when its variables are set:

| Feature          | Required variables                                         |
| ---------------- | ---------------------------------------------------------- |
| StereoTool       | `STEREOTOOL_LICENSE` (ZuidWest and BredaNu)                |
| DAB+             | `DAB_BITRATE`, `DAB_EDI_DESTINATIONS`                      |
| DAB+ PAD         | `DAB_METADATA_SOCKET`; `DAB_METADATA_SIZE` defaults to `8` |
| HLS              | `HLS_BUNNY_STORAGE_ZONE`, `HLS_BUNNY_ACCESS_KEY`           |
| `GET /status`    | `STATUS_BEARER_TOKEN`                                      |
| `POST /metadata` | `STREAM_METADATA_BEARER_TOKEN`                             |

## Runtime control

The control socket is enabled by default. Connect from the host with `socat - UNIX-CONNECT:/opt/liquidsoap/socket/liquidsoap.sock`. If you force a source that is not available, the radio source can go down, so use `radio_prod.auto` to restore automatic selection.

| Command                              | Result                                                   |
| ------------------------------------ | -------------------------------------------------------- |
| `radio_prod.status`                  | Show the mode (automatic or forced) and the active source |
| `radio_prod.force <source>`          | Force `studio_a`, `studio_b`, or `fallback`              |
| `radio_prod.auto`                    | Restore automatic source selection                       |
| `radio_prod.skip`                    | Skip the current source                                  |
| `studio_a.buffer`, `studio_b.buffer` | Show readiness, buffer, target and drift correction      |
| `studio_a.srt`, `studio_b.srt`       | Show SRT connection statistics                           |
| `silence.enable`, `silence.disable`  | Enable or disable failover on silence                    |
| `silence.status`                     | Show the silence detection state                         |
| `dab.status`                         | Show DAB+ TCP acknowledgement health                     |
| `hls.status`                         | Show local HLS and Bunny mirror health                   |

## HTTP API

Keep the API on a private network. Compose binds it to `127.0.0.1` by default, and containers on the same Docker network can use `http://liquidsoap:7000`. Both endpoints need a bearer token in the `Authorization` header and are registered only when their token variable is set. Use a different token for each.

`GET /status` returns the runtime state as JSON. The top-level status is `ok`, `degraded` (the emergency source is active or an enabled output is unhealthy), or `down` (no radio source). The response code is `200` for `ok` and `degraded`, `503` for `down`, and `401` for a bad token. `redundancy` is `lost` when a studio input is not `ok`, so failover to that studio is not possible. It does not change the top-level status. [docs/status-api.md](docs/status-api.md) describes every field, status value, and error code.

`POST /metadata` inserts now-playing metadata into the radio source, before processing and before the outputs. Liquidsoap only forwards what it receives here: the Icecast outputs send it as ICY updates, and HLS repeats it as timed ID3 in every segment. Liquidsoap generates no metadata of its own and drops the tags of the emergency audio file. DME ignores the ICY updates. DAB+ PAD and RDS do not pass through this endpoint, because zwfm-metadata sends them directly to ODR-PadEnc and to the StereoTool API.

```bash
curl http://127.0.0.1:7000/metadata --request POST \
  --header "Authorization: Bearer ${STREAM_METADATA_BEARER_TOKEN}" \
  --header "Content-Type: application/json" \
  --data '{"title":"Song title","artist":"Artist name"}'
```

`title` is required and cannot be empty, `artist` is optional, and extra JSON fields are ignored. A valid update returns `204`, invalid JSON or a missing title `400`, and a body over 16 KiB or any `Transfer-Encoding` header `413`. [zwfm-metadata](https://github.com/oszuidwest/zwfm-metadata) can call this endpoint with a URL output.

## Icecast and DME

Every station sends an MP3 stream and two AAC-LC streams to the configured Icecast server. The three outputs run independently, so when one mount fails, `GET /status` reports it and the other two continue. Radio Rucphen and BredaNu also send the high-bitrate AAC stream to two Dutch Media Exchange ingest points, as two separate Icecast-compatible outputs that receive the same audio at the same time. DME decides how it uses them. Both DME outputs use `ICECAST_BITRATE_AAC_HIGH`, so changing that value also changes the `.stl` Icecast mount.

## StereoTool and MicroMPX

The installer includes the StereoTool plugin, but processing starts only when `STEREOTOOL_LICENSE` is set. ZuidWest uses StereoTool for MicroMPX only, BredaNu also sends the StereoTool output to Icecast, DME, DAB+, and HLS, and Radio Rucphen does not load StereoTool at all. The web interface listens on host port `8080` by default. Set `STEREOTOOL_WEB_BIND=127.0.0.1` unless you need remote access.

## DAB+

`output.external` sends 48 kHz stereo WAV to ODR-AudioEnc, which produces DAB+ EDI. `DAB_BITRATE` is in kbps and must be a multiple of 8, from 8 to 192. Separate multiple EDI destinations with commas. A monitor checks the TCP acknowledgements of each `tcp://` destination and reports them in `GET /status` and `dab.status`. [docs/status-api.md](docs/status-api.md#outputsdab) describes the status values, the error codes, and what an ACK does and does not prove. When `DAB_METADATA_SOCKET` is set, ODR-AudioEnc reads PAD data from that socket and reserves `DAB_METADATA_SIZE` bytes per audio frame (default 8, valid 0 to 196). A larger value sends slides faster, but leaves less room for audio. The PAD data comes from ODR-PadEnc, which runs outside this project and receives its DL Plus text directly from zwfm-metadata.

## HLS through Bunny CDN

Liquidsoap writes an audio-only live window with three MPEG-TS variants (48 kbps HE-AAC, 96 kbps AAC-LC, and 192 kbps AAC-LC) to a tmpfs at `/hls` and mirrors it to Bunny Storage. A Bunny CDN pull zone serves the stream from `https://hls.example.com/{STATION_ID}/live.m3u8`. HLS failures do not stop the other outputs. [docs/hls-operations.md](docs/hls-operations.md) describes the writer, the mirror, the Bunny setup, the health values, and the troubleshooting steps.

## Troubleshooting

Start with `GET /status` and `docker compose logs -f`. If the source switches repeatedly, check `studio_a.srt` and `studio_b.srt` for round-trip time and packet drops, and change `SILENCE_THRESHOLD` or `SILENCE_SWITCH_SECONDS` only when valid audio is detected as silence. In `[align:3]` lines, `on_air` names the active source at log time. `measured_offset_s` is the estimated offset in seconds over the measurement window (positive means B is late, negative means A is late, and `null` means no reliable match). A numeric result can still be discarded if it has gone stale. If an Icecast mount is disconnected, check `outputs.icecast.streams`, the Icecast credentials, and whether the server is reachable. If DAB+ is degraded or down, run `dab.status`, check the TCP state and ACK age of each destination, and look for ODR-AudioEnc restarts in the logs. If HLS is stale or degraded, run `hls.status` and follow [docs/hls-operations.md](docs/hls-operations.md#troubleshooting). If StereoTool is not active, check that the station uses StereoTool, that `STEREOTOOL_LICENSE` is set, and that the web interface shows no license error.

## Development

The Dockerfile pins the Liquidsoap version. Check every station entry point and run the tests with the same image:

```bash
IMAGE="ghcr.io/savonet/liquidsoap:v$(grep "^ARG LIQUIDSOAP_VERSION" Dockerfile | cut -d= -f2)"

# Syntax check of every station entry point
for file in conf/*.liq; do
  docker run --rm -v "$PWD:/app" -w /app "$IMAGE" liquidsoap -c "$file"
done

# Liquidsoap and shell tests
for test in tests/*.liq; do
  docker run --rm -v "$PWD:/app" -w /app "$IMAGE" liquidsoap "$test"
done
./tests/test-dab-tcp-ack-monitor.sh
```

When you change shell or deployment files, also run:

```bash
shellcheck install.sh
docker compose config --quiet
liquidsoap-prettier -w "**/*.liq"
```

Build a local image and set `image` in the Compose file to `zwfm-liquidsoap:local` to run it:

```bash
docker buildx build --load -t zwfm-liquidsoap:local .
```

## License

Copyright 2026 Omroepstichting ZuidWest & Stichting Streekomroep voor de Baronie. Licensed under the [MIT License](LICENSE).

## Acknowledgments

- [Liquidsoap](https://www.liquidsoap.info/)
- [Icecast](https://icecast.org/)
- [StereoTool](https://www.stereotool.com/)
- [Opendigitalradio](https://github.com/Opendigitalradio)

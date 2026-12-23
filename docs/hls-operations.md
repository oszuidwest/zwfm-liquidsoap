# HLS operations

Liquidsoap writes an audio-only HLS live window to `HLS_DIR` and mirrors it to Bunny Storage, where a Bunny CDN pull zone serves the files to players. HLS is enabled when `HLS_BUNNY_STORAGE_ZONE` and `HLS_BUNNY_ACCESS_KEY` are set. The mirror writes to `https://<HLS_BUNNY_ENDPOINT>/<HLS_BUNNY_STORAGE_ZONE>/<STATION_ID>/`.

## Local writer

Compose mounts a 64 MB tmpfs at `/hls` in the container, so keep `HLS_DIR=/hls` with the provided Compose file. The live segments disappear when the container stops, and a full or read-only host filesystem cannot stop the writer.

The default ladder has three MPEG-TS variants: `aac_48.m3u8` with HE-AAC (`mp4a.40.5`) at 48 kbps (`HLS_BITRATE_LOW`), `aac_96.m3u8` with AAC-LC (`mp4a.40.2`) at 96 kbps (`HLS_BITRATE_MID`), and `aac_192.m3u8` with AAC-LC at 192 kbps (`HLS_BITRATE_HIGH`). The bitrate variables change the encoded bitrates but not the playlist names. Each segment carries the stream metadata as timed ID3.

`live.m3u8` is the main playlist. The defaults are 4-second segments (`HLS_SEGMENT_DURATION`) and 10 segments per media playlist (`HLS_SEGMENTS`). `HLS_SEGMENTS_OVERHEAD` defaults to `HLS_SEGMENTS + 3` (13). Liquidsoap deletes the oldest local segment when a variant has 23 segments on disk, so 12 segments that left the playlist stay available for clients that lag behind. Segment names are `<stream>_<unix time>_<position>.ts`. The names are unique across restarts, so the CDN can cache segments for a long time and the writer needs no persisted state. On every (re)start, the writer removes old playlists, segments, and temporary files from `HLS_DIR`.

## Mirror

Each variant playlist has its own mirror worker, and the main playlist has a fourth. Every worker runs once per second. On each pass it reads the newest local playlist and stops there when the playlist is the same as after the last successful pass. Otherwise it counts the segments that left the playlist without a confirmed upload as expired, uploads every unconfirmed segment in playlist order and stops at the first failure, and uploads the playlist when all its segments are confirmed and the content changed. A playlist is therefore published only after all segments in it are on the remote side, and when an upload fails, the previous valid playlist stays online. The main playlist is uploaded only after every variant playlist has been published at least once. Older local segments that are no longer in the playlist are skipped.

Uploads use `http.put` with a timeout of `max(0.1, min(10.0, HLS_SEGMENT_DURATION))` seconds, 4 seconds with the defaults. After a failed pass the worker waits 1 second, and the delay doubles up to `max(0.1, min(4.0, HLS_SEGMENT_DURATION))` seconds (also 4 seconds with the defaults). Each failed pass logs the number of failures in a row as `failed_passes`. When the current playlist and all its segments are confirmed remotely, the worker resets the delay, logs the recovery and counts the outage once in `recovered_uploads`. A missing, empty or unreadable local playlist does not end an outage. A segment that leaves the playlist without a confirmed upload is logged as expired and counted in `expired_segments`.

## Remote cleanup

Segments are uploaded to a folder per UTC hour, taken from the time in the segment name, for example `<STATION_ID>/2026120817/aac_96_1796749292_1.ts`, and the segment lines of each variant playlist are rewritten to `2026120817/<name>` before upload. Playlists stay in `<STATION_ID>/`. Bunny lists a directory slowly once files have been rotated in it for a long time, so cleanup never lists.

A cleanup task runs every 5 minutes. It keeps the folders of the current and the previous UTC hour and deletes the 24 folders before those with one recursive `DELETE` per folder. Cleanup therefore never deletes a segment within an hour after it was made. A playlist covers about 40 seconds by default, and [RFC 8216 section 6.2.2](https://www.rfc-editor.org/rfc/rfc8216#section-6.2.2) asks for one segment duration plus one playlist duration after a segment leaves the playlist, so the previous hour is a buffer as long as the published playlist keeps moving and a segment's time in the playlist plus that retention, about `(2 × HLS_SEGMENTS + 1) × HLS_SEGMENT_DURATION` after the segment is closed (84 seconds by default), stays under an hour. Playlist windows of 30 minutes or more are not supported. A stuck playlist gets no exception: its segments are deleted on the same schedule. A successful `DELETE` or a `404` moves an in-memory cursor past that folder. A failed delete is logged, does not change the health status, and is retried in later passes while the folder is still among those 24. Deletes time out after 60 seconds. Older folders, for example after deletes failed for a day, and segments in the station root from before the hour folders, are not deleted and must be removed by hand.

## Failure isolation and health

- The HLS source runs on its own clock. A clock error sets `local.error` to `clock_error` and does not affect the other outputs. Before the writer starts, it checks that `HLS_DIR` is writable, otherwise `local.error` is `dir_not_writable`.
- A watchdog runs every 5 seconds and tries to recreate the writer after a writer error (`clock_error` or `dir_not_writable`). A writer that is only `stalled` is reported but not recreated. The delay between attempts doubles from 5 seconds to 5 minutes and resets after 2 minutes without a writer error. The writer does not use `persist_at`, so each new writer starts a fresh timeline.
- Mirror workers catch their own exceptions and report them as `worker_failed`. Cleanup exceptions are only logged. Neither stops the writer or the other outputs. Health is computed when `GET /status` or `hls.status` asks for it, outside the mirror workers, so a blocked upload does not freeze the status.

The local writer becomes `degraded` with error `stalled` when no playlist is written for `max(15.0, HLS_SEGMENT_DURATION * 4.0)` seconds, which is 16 seconds with the defaults. The mirror uses the same threshold for `published_age_seconds`, so uploads can succeed and the mirror can still report `stalled` when the published audio is too old. A slow but successful upload can exceed the threshold, and upload timeouts do not extend it. When the local writer stalls, the mirror stalls with it, so if both report `stalled`, check the writer first. The fields and error codes are described in [Status API](status-api.md#outputshls).

## Bunny setup

1. Create a Bunny Storage zone for HLS only, so that its password gives access to the live stream objects only. Note its read/write password and its regional API endpoint.
2. Set `HLS_BUNNY_STORAGE_ZONE`, `HLS_BUNNY_ACCESS_KEY`, and `HLS_BUNNY_ENDPOINT`, then connect the storage zone to a Bunny CDN pull zone and configure its hostname.
3. Enable CORS for the `m3u8` and `ts` extensions if browsers play the stream from another origin.
4. Set a cache time of 1 to 2 seconds for `*.m3u8` and a long cache time, for example one day, for `.ts` files. Keep Perma-Cache disabled, because live playlists are overwritten in place.

The player URL is `https://hls.example.com/{STATION_ID}/live.m3u8`. Check the public stream with `ffprobe https://hls.example.com/zuidwest/live.m3u8` and the cache headers with `curl --silent --head https://hls.example.com/zuidwest/live.m3u8`. Expect one `mp4a.40.5` variant and two `mp4a.40.2` variants, media playlists that change, no segment that returns `404`, and cache lifetimes that match the configuration. HLS clients must pass timed ID3 metadata to the player application; in hls.js, use the `Hls.Events.FRAG_PARSING_METADATA` event.

## Troubleshooting

Check `hls.status`. `local=<code>` shows a writer or tmpfs problem, and `mirror=<code>` shows an upload problem or old published audio. If both show `stalled`, check the writer first. If only the mirror is stalled, check the upload latency and the pending counts in `GET /status`, the Bunny credentials and endpoint, and the playlist cache rule and CORS settings of the pull zone. Check the tmpfs with `docker exec liquidsoap df -h /hls`.

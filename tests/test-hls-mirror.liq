# Mirror tests with simulated uploads and time.
let STATION_ID = "test"
let HLS_BUNNY_STORAGE_ZONE = "test-zone"
let HLS_BUNNY_ACCESS_KEY = "test-key"
let HLS_BUNNY_ENDPOINT = "https://storage.example.test/"
let HLS_DIR = file.temp_dir(cleanup=true, "hls-mirror-test")
let HLS_BITRATE_LOW = 48
let HLS_BITRATE_MID = 96
let HLS_BITRATE_HIGH = 192
let HLS_SEGMENT_DURATION = 4.0
let HLS_SEGMENTS = 10

let HLS_SEGMENTS_OVERHEAD = 5

%include "../conf/lib/62_output_hls.liq"

let playlist_name = "aac_96.m3u8"
let a = "aac_96_1000_0.ts"
let b = "aac_96_1004_1.ts"
let c = "aac_96_1008_2.ts"
let d = "aac_96_1012_3.ts"

def write_playlist(segments) =
  let content = "#EXTM3U\n" ^ string.concat(separator="\n", segments) ^ "\n"
  file.write(data=content, "#{HLS_DIR}/#{playlist_name}")
  content
end

let fake_now = ref(1004.0)
let calls = ref([])
let messages = ref([])
let failing_name = ref("")
let upload_hook = ref(fun () -> ())

def has_message(part) =
  list.exists(
    fun (message) -> string.contains(substring=part, message),
    messages()
  )
end

def fake_put(name, on_error) =
  calls := [...calls(), name]
  getter.get(upload_hook())
  let fail = name == failing_name()
  if fail then on_error("upload_failed", name) end
  not fail
end

def create_worker(~ready={true}) =
  hls_create_playlist_worker(
    playlist_name,
    ready=ready,
    now=fake_now,
    put_file=fun (local_path, ~on_error) ->
      fake_put(path.basename(local_path), on_error),
    put_data=fun (name, _, ~on_error) -> fake_put(name, on_error),
    report=fun (_, message) -> messages := [message, ...messages()]
  )
end

assert(hls_publication_timeout == 4.0)
assert(hls_publication_retry_delay_max == 4.0)
assert(hls_segment_time("legacy.ts") == null)
assert(hls_segment_time(b) == 1004.0)

# Segment filenames encode generation time in seconds.
let before_name = float_of_int(int_of_float(time()))
let generated_time =
  hls_segment_time(
    hls_segment_name({stream_name = "aac_96", position = 7, extname = "ts"})
  )
assert(null.defined(generated_time))
assert(null.get(generated_time) >= before_name)
assert(null.get(generated_time) <= time())

# Retries back off 1, 2, 4, 4 seconds; segments must upload before the playlist.
let first = write_playlist([a, b])
let worker = create_worker()
failing_name := a
def assert_attempts(timestamp, count) =
  fake_now := timestamp
  worker.run()
  assert(list.length(calls()) == count)
end
assert_attempts(1004.0, 1)
assert(calls() == [a])
assert(worker.pending() == {segments = 2, playlists = 1})
assert(worker.published_at() == null)
assert_attempts(1004.0, 1)
assert_attempts(1005.0, 2)
assert_attempts(1006.0, 2)
assert_attempts(1007.0, 3)
assert_attempts(1010.0, 3)
assert_attempts(1011.0, 4)
assert_attempts(1014.0, 4)
assert(r/failed_passes=4$/.test(list.hd(messages())))
assert(worker.error() == "upload_failed")
failing_name := ""
assert_attempts(1015.0, 7)
assert(calls() == [a, a, a, a, a, b, playlist_name])
assert(worker.synced_playlist() == first)
assert(worker.error() == "")
assert(worker.pending() == {segments = 0, playlists = 0})
assert(worker.published_at() == 1004.0)
assert(worker.recovered_uploads() == 1)
assert(
  has_message(
    "#{playlist_name} after 4 failed pass(es)"
  )
)

# A pass over a confirmed playlist stops early and sets nothing.
worker.published_at := 0.0
assert_attempts(1020.0, 7)
assert(worker.published_at() == 0.0)

# Failed playlist uploads preserve publication and reuse uploaded segments.
ignore(write_playlist([b, c]))
failing_name := playlist_name
calls := []
worker.run()
assert(calls() == [c, playlist_name])
assert(worker.synced_playlist() == first)
assert(worker.pending() == {segments = 0, playlists = 1})
failing_name := ""
fake_now := 1021.0

# Pending counts follow the live window during a slow playlist upload.
upload_hook :=
  fun () ->
    begin
      ignore(write_playlist([c, d]))
      assert(worker.pending() == {segments = 1, playlists = 1})
    end
worker.run()
upload_hook := fun () -> ()
assert(calls() == [c, playlist_name, playlist_name])
assert(worker.pending() == {segments = 1, playlists = 1})
assert(worker.published_at() == 1008.0)
assert(worker.recovered_uploads() == 2)
worker.run()
assert(worker.pending() == {segments = 0, playlists = 0})
assert(worker.published_at() == 1012.0)

# Outages preserve the published playlist. Expiry counts unconfirmed segments,
# including unattempted uploads; remote delivery remains unknown.
fake_now := 2000.0
let previous = write_playlist([a])
let outage = create_worker()
outage.run()
ignore(write_playlist([b, c]))
failing_name := b
calls := []
outage.run()
for _ = 1 to 20 do
  fake_now := fake_now() + 4.0
  outage.run()

end
assert(list.length(calls()) == 21)
assert(outage.synced_playlist() == previous)
assert(outage.published_at() == 1000.0)
assert(outage.expired_segments() == 0)

# A playlist that is briefly missing neither ends the outage nor delays a retry.
file.remove("#{HLS_DIR}/#{playlist_name}")
fake_now := fake_now() + 4.0
outage.run()
assert(outage.error() == "upload_failed")
assert(outage.recovered_uploads() == 0)
ignore(write_playlist([d]))
assert(outage.pending() == {segments = 1, playlists = 1})
failing_name := ""
calls := []
outage.run()
assert(calls() == [d, playlist_name])
assert(outage.expired_segments() == 2)
assert(outage.recovered_uploads() == 1)
list.iter(
  fun (message) -> assert(has_message(message)),
  [
    "segment expired for #{b}",
    "segment expired for #{c}",
    "remote delivery unknown"
  ]
)
outage.run()
assert(outage.expired_segments() == 2)

# Transport exceptions remain retryable.
ignore(write_playlist([a]))
let exception_worker = create_worker()
upload_hook := fun () -> error.raise(error.invalid, "simulated")
exception_worker.run()
assert(exception_worker.error() == "worker_failed")
assert(exception_worker.published_at() == null)
upload_hook := fun () -> ()

# An outage counts once, whatever failed during it.
failing_name := a
fake_now := fake_now() + 1.0
exception_worker.run()
assert(exception_worker.error() == "upload_failed")
failing_name := playlist_name
fake_now := fake_now() + 2.0
exception_worker.run()
assert(exception_worker.recovered_uploads() == 0)
failing_name := ""
fake_now := fake_now() + 4.0
exception_worker.run()
assert(exception_worker.error() == "")
assert(exception_worker.published_at() == 1000.0)
assert(exception_worker.recovered_uploads() == 1)

# A return to the confirmed playlist also ends an outage.
ignore(write_playlist([b]))
failing_name := b
exception_worker.run()
ignore(write_playlist([a]))
fake_now := fake_now() + 1.0
exception_worker.run()
assert(exception_worker.error() == "")
assert(exception_worker.recovered_uploads() == 2)

# No uploads or publication time until the writer is ready.
let ready = ref(false)
let waiting = create_worker(ready=ready)
calls := []
waiting.run()
assert(waiting.error() == "")
assert(waiting.published_at() == null)
assert(waiting.pending().playlists == 1)
assert(calls() == [])
ready := true
waiting.run()
assert(waiting.published_at() == 1000.0)
assert(calls() == [a, playlist_name])

# A playlist that cannot be read counts as pending.
let unreadable =
  create_worker(ready=fun () -> error.raise(error.invalid, "simulated"))
assert(unreadable.pending() == {segments = 0, playlists = 1})

# Health sums worker counters.
hls_mirror_workers :=
  [hls_create_playlist_worker(hls_main_playlist_name), worker, outage]
assert(hls_health().mirror.recovered_uploads == 3)
assert(hls_health().mirror.expired_segments == 2)

# Segments go to UTC hour folders; playlists point there.
assert(
  hls_remote_playlist("#EXTINF:4.0,\r\naac_96_1796749292_1.ts\r\n") ==
    "#EXTINF:4.0,\r\n2026120817/aac_96_1796749292_1.ts\r\n"
)

# Cleanup keeps the current and previous hour and deletes each older folder
# once, at most 24 back.
let deleted = ref([])
def cleanup(now) =
  deleted := []
  hls_mirror_cleanup_pass(
    now,
    fun (name) ->
      begin
        deleted := [...deleted(), name]
        true
      end
  )
end
cleanup(1796749292.0)
assert(list.length(deleted()) == 24)
assert(list.last(deleted()) == "2026120815/")
cleanup(1796749292.0)
assert(deleted() == [])
cleanup(1796752892.0)
assert(deleted() == ["2026120816/"])

shutdown()

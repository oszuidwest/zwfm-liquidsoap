# Icecast outputs: clock isolation and runtime health.

# GET /status providers, registered once per Icecast output.
let icecast_output_health_providers = ref([])

# Create one independently clocked Icecast output.
def output_icecast_stream(
  ~format,
  ~description,
  ~mount,
  ~audio_source,
  ~icecast_host=ICECAST_HOST,
  ~icecast_port=ICECAST_PORT,
  ~icecast_user="source",
  ~icecast_password=ICECAST_SOURCE_PASSWORD
) =
  # Include the host to disambiguate identical mounts in clock warnings.
  def slug(s) =
    string.replace(pattern="[^A-Za-z0-9]+", (fun (_) -> "_"), s)
  end
  let stream_id = "icecast_#{slug(mount)}_#{slug(icecast_host)}"

  # Isolate this output in its own clock domain.
  let clocked_source = mksafe(buffer(id="buf_#{stream_id}", audio_source))
  let connected = ref(false)

  let icecast_output =
    output.icecast(
      id=stream_id,
      format,
      host=icecast_host,
      port=icecast_port,
      user=icecast_user,
      password=icecast_password,
      mount=mount,
      name=STATION_NAME,
      description=description,
      clocked_source
    )
  icecast_output.on_connect(synchronous=true, fun () -> connected := true)
  icecast_output.on_disconnect(synchronous=true, fun () -> connected := false)

  def health() =
    {
      id = stream_id,
      host = icecast_host,
      port = icecast_port,
      mount = mount,
      connected = connected()
    }
  end

  icecast_output_health_providers :=
    list.append(icecast_output_health_providers(), [health])
  icecast_output
end

# AAC-LC for the public streams and the Dutch Media Exchange.
def icecast_aac(bitrate) =
  %fdkaac(
    channels = 2,
    samplerate = 48000,
    bitrate = bitrate,
    afterburner = true,
    aot = 'mpeg4_aac_lc',
    transmux = 'adts'
  )
end

# The three streams every station offers its listeners.
def output_public_streams(audio_source) =
  output_icecast_stream(
    format=%ffmpeg(
      format = "mp3",
      %audio(
        codec = "libmp3lame",
        b = "#{ICECAST_BITRATE_MP3}k",
        ar = 48000,
        ac = 2
      )
    ),
    description="Hoge Kwaliteit Stream (#{ICECAST_BITRATE_MP3}kbit MP3)",
    mount=ICECAST_MOUNT_MP3,
    audio_source=audio_source
  )
  output_icecast_stream(
    format=icecast_aac(ICECAST_BITRATE_AAC_LOW),
    description="Mobile Stream (#{ICECAST_BITRATE_AAC_LOW}kbit AAC)",
    mount=ICECAST_MOUNT_AAC_LOW,
    audio_source=audio_source
  )
  output_icecast_stream(
    format=icecast_aac(ICECAST_BITRATE_AAC_HIGH),
    description="Transport Stream (#{ICECAST_BITRATE_AAC_HIGH}kbit AAC)",
    mount=ICECAST_MOUNT_AAC_HIGH,
    audio_source=audio_source
  )
end

# Dutch Media Exchange: one stream to two ingestion points.
def output_dme_streams(audio_source) =
  def send(point) =
    let setting = fun (key) -> environment.get("DME_#{point}_#{key}")
    output_icecast_stream(
      format=icecast_aac(ICECAST_BITRATE_AAC_HIGH),
      description="",
      mount=environment.get("DME_MOUNT_POINT"),
      icecast_host=setting("HOST"),
      icecast_port=int_of_string(setting("PORT")),
      icecast_user=setting("USER"),
      icecast_password=setting("PASSWORD"),
      audio_source=audio_source
    )
  end
  list.iter(send, ["PRIMARY", "SECONDARY"])
end

# Keep this after the factory so Liquidsoap infers complete provider records.
def icecast_health() =
  let streams =
    list.map(
      fun (get_health) -> get_health(),
      icecast_output_health_providers()
    )
  let status =
    if
      list.is_empty(streams)
    then
      "disabled"
    elsif
      list.for_all(fun (item) -> item.connected, streams)
    then
      "ok"
    elsif
      list.exists(fun (item) -> item.connected, streams)
    then
      "degraded"
    else
      "down"
    end
  {status = status, streams = streams}
end

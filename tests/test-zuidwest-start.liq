# ZuidWest starts without a StereoTool license. `liquidsoap -c` does not notice
# an output that refuses its source.
environment.set("STATION_ID", "test")
environment.set(
  "STATION_NAME",
  "Test Station"
)
environment.set("ICECAST_HOST", "127.0.0.1")
environment.set("ICECAST_PORT", "65534")
environment.set("ICECAST_SOURCE_PASSWORD", "test")
environment.set("SRT_PASSPHRASE", "test-passphrase")
environment.set("EMERGENCY_ALLOW_BLANK", "true")
environment.set("SERVER_SOCKET_ENABLED", "false")
environment.set("STEREOTOOL_LICENSE", "")

%include "../conf/zuidwest.liq"

assert(not stereotool_enabled)
thread.run(delay=1.0, shutdown)

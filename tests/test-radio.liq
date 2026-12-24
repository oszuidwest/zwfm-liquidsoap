# The radio switch: priority, holding, forcing, and the title on air.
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

%include "../conf/lib/00_settings.liq"
%include "../conf/lib/10_logging.liq"
%include "../conf/lib/20_state.liq"
%include "../conf/lib/30_silence.liq"
%include "../conf/lib/40_source_fallback.liq"
%include "../conf/lib/41_source_studio.liq"
%include "../conf/lib/42_studio_align.liq"
%include "../conf/lib/60_output_icecast.liq"
%include "../conf/lib/61_output_dab.liq"
%include "../conf/lib/62_output_hls.liq"
%include "../conf/lib/70_http.liq"
%include "../conf/lib/80_server.liq"
%include "../conf/lib/90_radio.liq"

let a_ready = ref(true)
let b_ready = ref(true)
let a = source.available(sine(), a_ready)
let b = source.available(sine(), b_ready)
let radio =
  create_radio(
    standby=b,
    sources=[("studio_a", a), ("studio_b", b), ("fallback", blank())]
  )

# Pull frames by hand.
let main = clock.create(sync="passive")
clock(output.dummy(fallible=true, radio).clock).unify(main)
let main = clock(main)
main.start()

def on_air(~held=-1, forced, a, b) =
  a_ready := a
  b_ready := b
  radio.held := held
  set_forced_source(forced)
  main.tick()
  main.tick()
  radio.is_ready() ? radio.active_source() : "none"
end

assert(on_air("", true, true) == "studio_a")
assert(on_air("", false, true) == "studio_b")
assert(on_air("", false, false) == "fallback")

# Only automatic selection holds B.
assert(on_air(held=1, "", true, true) == "studio_b")
assert(on_air(held=1, "", true, false) == "studio_a")
assert(on_air(held=1, "studio_a", true, true) == "studio_a")

# A forced source has no fallback.
assert(on_air("studio_b", true, true) == "studio_b")
assert(on_air("studio_b", true, false) == "none")

# Forcing or releasing the source on air keeps its title, also while B is held.
def keeps_title(~held=-1, name) =
  def check(forced) =
    assert(on_air(held=held, forced, true, true) == name)
    let tags = radio.last_metadata() ?? []
    assert(tags["title"] == name)
  end
  ignore(on_air(held=held, "", true, true))
  radio.insert_metadata([("title", name)])
  check("")
  check(name)
  check("")
end
keeps_title("studio_a")
keeps_title(held=1, "studio_b")
exit(0)

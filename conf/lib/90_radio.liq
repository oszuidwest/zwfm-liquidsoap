# Radio source factory
# Builds the main radio source from named inputs with fallback, force support,
# and server commands — all derived from a single source list

# Register server commands for the radio source (status, force, auto, skip)
def register_radio_commands(s, active_source, ~sources) =
  if
    SERVER_SOCKET_ENABLED
  then
    let source_id = source.id(s)

    # Get status command
    server.register(
      description="Show current mode and active source",
      "#{source_id}.status",
      fun (_) ->
        "Mode: #{radio_mode()}, Active: #{active_source()}"
    )

    # Derive valid source names from the sources list
    let source_names = list.map(fun (item) -> fst(item), sources)
    let source_names_str =
      string.concat(
        separator=", ",
        source_names
      )

    # Force specific source command
    server.register(
      description="Force a specific source (#{source_names_str})",
      "#{source_id}.force",
      fun (arg) ->
        begin
          if
            list.mem(arg, source_names)
          then
            set_forced_source(arg)
            "Forced source: #{arg}"
          else
            "Invalid source. Use: #{source_names_str}"
          end
        end
    )

    # Return to auto mode command
    server.register(
      description="Return to automatic fallback mode",
      "#{source_id}.auto",
      fun (_) ->
        begin
          set_forced_source("")
          "Switched to AUTO mode"
        end
    )

    # Skip to next available source command
    server.register(
      description="Skip to next available source",
      "#{source_id}.skip",
      fun (_) ->
        begin
          source.skip(s)
          "Skipped to next source"
        end
    )
  end
end

# Build the main radio source from a list of named sources in priority order
# Creates one switch with force support and registers the server commands
# Returns the wired radio source
def create_radio(~sources, ~standby) =
  # A forced source leaves only itself. While held is 0 or more, automatic
  # selection puts an available standby input first.
  let held = ref(-1)
  let entries =
    list.map(
      fun ((name, src)) -> ({is_auto_mode() or should_use_source(name)}, src),
      sources
    )
  let radio =
    switch(
      id="radio_prod",
      track_sensitive=false,
      list.add(({is_auto_mode() and held() >= 0}, standby), entries)
    )

  # Ask the switch which source it selected. This remains accurate when a
  # requested forced source is unavailable.
  let names_by_id =
    list.map(fun ((name, src)) -> (source.id(src), name), sources)
  def active_source() =
    null.case(
      radio.selected(),
      {"unknown"},
      fun (s) -> list.assoc(default="unknown", source.id(s), names_by_id)
    )
  end

  # Register server commands for source control
  register_radio_commands(radio, active_source, sources=sources)

  # Expose runtime status and accept optional external now-playing updates.
  register_http_endpoints(radio, active_source, sources=sources)

  radio.{active_source = active_source, held = held}
end

# Studio A first, then B, then the emergency fallback. B waits for a returning A
# to be aligned.
def create_studio_radio() =
  let studio_a = create_studio_input(id="studio_a", port=SRT_PORT_PRIMARY)
  let studio_b = create_studio_input(id="studio_b", port=SRT_PORT_SECONDARY)
  let radio =
    create_radio(
      standby=studio_b,
      sources=[
        ("studio_a", studio_a),
        ("studio_b", studio_b),
        ("fallback", emergency_fallback)
      ]
    )
  align_studio_inputs(studio_a, studio_b, radio)
  radio
end

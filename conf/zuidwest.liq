# ZuidWest FM - Station configuration
# The studio signal is already processed before it reaches this system
# Uses the incoming audio directly for all Liquidsoap outputs
# StereoTool is used separately to generate the MicroMPX transport

# Load libraries in order
%include "lib/00_settings.liq"
%include "lib/10_logging.liq"
%include "lib/20_state.liq"
%include "lib/30_silence.liq"
%include "lib/40_source_fallback.liq"
%include "lib/41_source_studio.liq"
%include "lib/42_studio_align.liq"
%include "lib/50_processing.liq"
%include "lib/60_output_icecast.liq"
%include "lib/61_output_dab.liq"
%include "lib/62_output_hls.liq"
%include "lib/70_http.liq"
%include "lib/80_server.liq"
%include "lib/90_radio.liq"

# Both studios with the emergency fallback behind them
let radio = create_studio_radio()

# Start StereoTool for MicroMPX transport (not used in Liquidsoap audio chain).
# Keep an output attached so the processing branch is continuously consumed.
let radio_processed = create_processed_audio(radio)
if
  stereotool_enabled
then
  ignore(output.dummy(id="stereotool_driver", radio_processed))
end

# Output streams - ZuidWest uses the already processed incoming audio directly
output_public_streams(radio)
output_dab_stream(radio)
output_hls_stream(radio)

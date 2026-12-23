# BredaNu - Station configuration
# Uses StereoTool-processed audio for all outputs, includes DME integration
# StereoTool also generates the MicroMPX transport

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

# Process the audio and start the MicroMPX transport
let radio_processed = create_processed_audio(radio)

# Output streams - BredaNu uses processed audio
output_public_streams(radio_processed)
output_dme_streams(radio_processed)
output_dab_stream(radio_processed)
output_hls_stream(radio_processed)

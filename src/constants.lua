--- Constants used throughout the driver.

return {
  --- Show a property in the Composer UI.
  --- @type number
  SHOW_PROPERTY = 0,

  --- Hide a property in the Composer UI.
  --- @type number
  HIDE_PROPERTY = 1,

  --- Encoders and decoders the static AV connections cover. Must match MATRIX_SIZE
  --- in tools/generator/gen-connections.lua (test_generated.lua checks).
  --- @type integer
  MATRIX_SIZE = 64,

  --- The AV switch proxy binding.
  --- @type integer
  AVSWITCH_BINDING = 5001,

  --- The RS_232 consumer binding to a Control4 serial port, for serial control of
  --- the X4UH-CB controller.
  --- @type integer
  CONTROLLER_SERIAL_BINDING = 1,

  --- Encoder N's video input connection is ENCODER_CONNECTION_BASE + N.
  --- @type integer
  ENCODER_CONNECTION_BASE = 999,

  --- Decoder N's video output connection is DECODER_CONNECTION_BASE + N.
  --- @type integer
  DECODER_CONNECTION_BASE = 1999,

  --- Dynamic binding namespace for per-endpoint IR_OUT provider bindings.
  --- @type string
  NS_IR = "TOVI_IR",

  --- Dynamic binding namespace for per-endpoint RS_232 provider bindings.
  --- @type string
  NS_SERIAL = "TOVI_SERIAL",

  --- Dynamic event and conditional namespace for per-endpoint health.
  --- @type string
  NS_ENDPOINT = "TOVI_ENDPOINT",

  --- Persist key for saved routing presets.
  --- @type string
  PRESETS_PERSIST_KEY = "RoutingPresets",
}

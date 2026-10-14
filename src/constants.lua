--- Constants used throughout the driver.

return {
  --- Show a property in the Composer UI.
  --- @type number
  SHOW_PROPERTY = 0,

  --- Hide a property in the Composer UI.
  --- @type number
  HIDE_PROPERTY = 1,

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

  --- Dynamic conditional namespace for the programming conditionals whose list
  --- is the discovered endpoints.
  --- @type string
  NS_PROGRAMMING = "TOVI_PROGRAMMING",

  --- Persist key for saved routing presets.
  --- @type string
  PRESETS_PERSIST_KEY = "RoutingPresets",

  --- Persist key for the events still waiting to fire, so a reload does not lose them.
  --- @type string
  ANNOUNCEMENTS_PERSIST_KEY = "Announcements",

  --- Persist key for the sequence number of the last queued event taken off the queue.
  --- @type string
  ANNOUNCED_PERSIST_KEY = "Announced",
}

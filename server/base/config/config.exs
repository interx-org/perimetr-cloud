import Config

config :perimetr_base, serve: config_env() != :test
config :logger, level: :warning

config :perimetr_base, PerimetrBase.Endpoint,
  adapter: PerimetrBase.LanAdapter,
  pubsub_server: PerimetrBase.PubSub,
  live_view: [signing_salt: "base-live-v1"]

config :phoenix, :filter_parameters, [
  "password",
  "code",
  "token",
  "sid",
  "details",
  "create_draft",
  "value"
]

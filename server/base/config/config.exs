import Config

config :perimetr_base, serve: config_env() != :test

config :perimetr_base, :cloud,
  host: PerimetrCloud.Host,
  office: PerimetrCloud.Office,
  backup: PerimetrCloud.Backup,
  outside: PerimetrCloud.Outside,
  text: PerimetrCloud.Office.Text,
  services:
    if(:os.type() == {:unix, :darwin}, do: PerimetrCloud.Launchd, else: PerimetrCloud.Systemd)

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

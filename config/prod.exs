import Config

# Do not print debug messages in production
config :logger, level: :info

config :nerves_hub, NervesHub.Repo, pool_size: 20
config :nerves_hub, NervesHubWeb.DeviceEndpoint, server: true

# `mix assets.deploy` runs `phx.digest`, which writes this manifest. With it,
# `~p` and `static_path/1` link to each asset's digested copy, which
# `Plug.Static` tells browsers to cache for a year.
config :nerves_hub, NervesHubWeb.Endpoint,
  server: true,
  cache_static_manifest: "priv/static/cache_manifest.json"

config :phoenix, logger: false

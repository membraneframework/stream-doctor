import Config

config :stream_doctor,
  ip: :loopback,
  port: 4040,
  viewer_restarts: 5,
  viewer_restart_delay_ms: 1_000,
  max_file_jobs: 2,
  file_timeout_ms: 240_000,
  max_upload_bytes: 2_000_000_000

config :logger, level: :info

import_config "#{config_env()}.exs"

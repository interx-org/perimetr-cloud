defmodule PerimetrBase.Repo do
  use Ecto.Repo, otp_app: :perimetr_base, adapter: Ecto.Adapters.Postgres

  alias PerimetrBase.{DatabaseConfig, RuntimeConfig}

  @impl true
  def init(_context, config) do
    serve = Application.fetch_env!(:perimetr_base, :serve)
    schema = DatabaseConfig.schema!(serve, config[:qa_schema])
    # Standalone repository starts must enforce the same installer contract.
    runtime = RuntimeConfig.load!()
    ^runtime = Keyword.get(config, :qa_runtime, runtime)

    # No URL, socket, connection override or credentials from application config.
    opts =
      config
      |> Keyword.take([:name, :otp_app, :telemetry_prefix, :timeout, :repo, :stacktrace])
      |> Keyword.merge(DatabaseConfig.options!())
      |> Keyword.merge(RuntimeConfig.connection_options(runtime, &Postgrex.query/3))
      |> Keyword.merge(
        parameters: [search_path: schema, default_transaction_isolation: "read committed"],
        pool_size: 4,
        log: false,
        show_sensitive_data_on_connection_error: false
      )

    {:ok, opts}
  end
end

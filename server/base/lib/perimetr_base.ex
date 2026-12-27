defmodule PerimetrBase.Application do
  use Application

  @impl true
  def start(_type, _args) do
    if Application.fetch_env!(:perimetr_base, :serve) do
      PerimetrBase.start_link(dir: System.fetch_env!("BASE_DATA"), http: true)
    else
      Supervisor.start_link([], strategy: :one_for_one)
    end
  end
end

defmodule PerimetrBase do
  use Supervisor

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    runtime = PerimetrBase.RuntimeConfig.load!()
    storage = PerimetrBase.Storage.prepare!(Keyword.fetch!(opts, :dir))

    dir = Path.dirname(storage.code)
    docs = PerimetrBase.DriveDocs.config!() != nil
    if docs and not runtime.drive, do: raise(ArgumentError, "CLOUD_DOCS_KEY requires Drive")
    # A forced stop leaves the old port behind, also when Docs is now disabled.
    PerimetrBase.DataFiles.clear_port!(dir)

    children = [
      {PerimetrBase.Repo, qa_schema: opts[:qa_schema], qa_runtime: runtime},
      PerimetrBase.DriveSlots,
      {PerimetrBase.Gate, {storage, runtime}}
    ]

    children =
      children ++
        if(docs, do: [{PerimetrBase.DriveDocs, dir}], else: []) ++
        [
          {Phoenix.PubSub, name: PerimetrBase.PubSub},
          %{
            id: PerimetrBase.Endpoint,
            type: :supervisor,
            start: {PerimetrBase.Endpoint, :boot, [Keyword.fetch!(opts, :http), runtime]}
          }
        ]

    Supervisor.init(children, strategy: :one_for_all, max_restarts: 0)
  end
end

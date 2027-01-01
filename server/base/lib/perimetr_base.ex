defmodule PerimetrBase.Application do
  use Application

  @impl true
  def start(_type, _args) do
    if Application.fetch_env!(:perimetr_base, :serve) do
      :ok = journal()
      if System.get_env("PERIMETR_HOST") == "1", do: PerimetrCloud.Leash.hold()
      PerimetrCloud.Runtime.boot()
    else
      Supervisor.start_link([], strategy: :one_for_one)
    end
  end

  # The level of the configuration, warning, stays for the libraries. Our own
  # notices tell what the service did. They name no file, user or key.
  def journal, do: Logger.put_application_level(:perimetr_base, :notice)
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
    if docs and not runtime.drive, do: raise(ArgumentError, "CLOUD_DOCS_ORIGIN requires Drive")

    children = [
      {PerimetrBase.Repo, qa_schema: opts[:qa_schema], qa_runtime: runtime},
      PerimetrBase.DriveSlots,
      PerimetrBase.DriveReaders,
      {PerimetrBase.DriveSpace, dir},
      {PerimetrBase.Gate, {storage, runtime}},
      PerimetrBase.DrivePages,
      PerimetrBase.DriveSearch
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

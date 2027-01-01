defmodule PerimetrCloud.Nightly do
  @moduledoc """
  The nightly copy of a server without systemd: the service makes it itself.

  A copy is due when none was finished since the last 02:00 UTC, so a computer
  that was off at night catches up. Failures are logged and tried again; they
  never end the service. Where `config.json` names a systemd unit, its timer
  does this; on Windows the owner window also leaves online `copy-request.json`
  jobs here so manual and nightly copies run one at a time without stopping the site.
  While any copy runs, `copying.txt` is there, in the folder `service` of Windows or beside
  the data of a Mac: whoever stops the service for something else waits for its end.
  """
  use GenServer, shutdown: 15_000
  alias PerimetrCloud.{Backup, Files, Install, Refused}
  require Logger

  @first 5 * 60 * 1000
  @check 10 * 60 * 1000
  @retry 60 * 60 * 1000
  @request_check 1000
  @keep 14
  @hour ~T[02:00:00]
  @request "service/copy-request.json"
  @failed "service/copy-failed.txt"
  @mark "copying.txt"

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Whether no copy of these names was made since the last 02:00 UTC."
  def due?(names, now) do
    today = DateTime.new!(DateTime.to_date(now), @hour)
    since = if DateTime.compare(now, today) == :lt, do: DateTime.add(today, -1, :day), else: today
    [since, now] = for time <- [since, now], do: Calendar.strftime(time, "%Y%m%dT%H%M%SZ")

    not Enum.any?(names, fn name ->
      Backup.tag?(name) and binary_part(name, 0, 16) >= since and binary_part(name, 0, 16) <= now
    end)
  end

  @doc "Removes the mark of a copy that broke off with the service. Every start does this first."
  def unmark(home), do: File.rm(mark_path(home))

  @doc "Whether the service of this folder is making a copy. Of a stopped service it tells nothing."
  def copying?(home), do: File.exists?(mark_path(home))

  @doc "The private folder of the copies; it is made when it is missing."
  def folder!(home), do: ensure_folder!(folder(home))

  defp ensure_folder!(copies) do
    if File.exists?(copies), do: Files.private!(copies), else: Files.mkdir!(copies)
    copies
  end

  defp folder(home), do: Path.join(home, "copies")

  @impl true
  def init(opts) do
    home = opts[:home]

    if external_timer?(home) do
      :ignore
    else
      Process.flag(:trap_exit, true)
      Process.send_after(self(), :check, opts[:copy_first] || @first)
      req_ms = opts[:request_check] || @request_check
      Process.send_after(self(), :poll_request, req_ms)

      {:ok,
       %{
         home: home,
         check: opts[:copy_check] || @check,
         retry: opts[:copy_retry] || @retry,
         request_check: req_ms,
         task: nil,
         kind: nil
       }}
    end
  end

  @impl true
  def handle_info(:poll_request, %{task: nil} = data) do
    req_path = Path.join(data.home, @request)

    if File.exists?(req_path) do
      mark(data.home)
      {:ok, task} = Task.start_link(fn -> handle_request(data.home, req_path) end)
      {:noreply, %{data | task: task, kind: :request}}
    else
      Process.send_after(self(), :poll_request, data.request_check)
      {:noreply, data}
    end
  end

  def handle_info(:poll_request, data) do
    Process.send_after(self(), :poll_request, data.request_check)
    {:noreply, data}
  end

  def handle_info(:check, %{task: nil} = data) do
    if settled?(data.home) and not external_timer?(data.home) and
         due?(names(copies_of(data.home)), DateTime.utc_now()) do
      mark(data.home)
      {:ok, task} = Task.start_link(fn -> copy(data) end)
      {:noreply, %{data | task: task, kind: :nightly}}
    else
      {:noreply, later(data, data.check)}
    end
  end

  def handle_info(:check, data), do: {:noreply, later(data, data.check)}

  def handle_info({:EXIT, task, reason}, %{task: task, kind: :request} = data)
      when is_pid(task) do
    _ = reason
    unmark(data.home)
    Process.send_after(self(), :poll_request, data.request_check)
    {:noreply, %{data | task: nil, kind: nil}}
  end

  def handle_info({:EXIT, task, reason}, %{task: task} = data) when is_pid(task) do
    unmark(data.home)
    wait = if reason == :normal, do: data.check, else: data.retry
    {:noreply, later(%{data | task: nil, kind: nil}, wait)}
  end

  def handle_info(_, data), do: {:noreply, data}

  # The next run removes what an interrupted copy leaves.
  @impl true
  def terminate(_, %{task: nil}), do: :ok

  def terminate(_, %{task: task} = data) do
    Process.exit(task, :kill)
    unmark(data.home)

    receive do
      {:EXIT, ^task, _} -> :ok
    after
      5000 -> :ok
    end
  end

  # Without the mark a copy is only less protected, so a failure here stops nothing.
  defp mark(home), do: File.write(mark_path(home), "copy")

  # Only the installer of Windows makes the folder `service`.
  defp mark_path(home) do
    service = Path.join(home, "service")
    Path.join(if(File.dir?(service), do: service, else: home), @mark)
  end

  defp later(data, wait) do
    Process.send_after(self(), :check, wait)
    data
  end

  defp copy(data) do
    cfg = settings!(data.home)
    ensure_folder!(cfg["copies"])
    :ok = PerimetrCloud.System.part(:backup).scheduled(cfg)
  rescue
    error in Refused -> failed(error.message)
    error -> failed(inspect(error.__struct__))
  catch
    :exit, _ -> failed("the database did not answer")
  end

  defp handle_request(home, req_path) do
    failed_path = Path.join(home, @failed)
    File.rm(failed_path)

    try do
      cfg = settings!(home)
      ensure_folder!(cfg["copies"])

      case req_path |> Files.read!(4096) |> Jason.decode!() do
        %{"action" => "copy"} ->
          cfg = Map.put(cfg, "asked", true)
          :ok = PerimetrCloud.System.part(:backup).scheduled(cfg)

        %{"action" => "outside", "target" => target} when is_binary(target) ->
          _ = PerimetrCloud.System.part(:outside).configure(cfg, target)
          :ok

        _ ->
          raise Refused, "the request is damaged"
      end
    rescue
      error in Refused -> File.write(failed_path, error.message)
      error -> File.write(failed_path, "failed: #{inspect(error.__struct__)}")
    catch
      :exit, _ -> File.write(failed_path, "the database did not answer")
    after
      File.rm(req_path)
    end
  end

  defp external_timer?(home) do
    not Files.windows?() and Install.timer?() and
      with {:ok, raw} <- File.read(Path.join(home, "config.json")),
           {:ok, %{"name" => name}} when is_binary(name) <- Jason.decode(raw) do
        true
      else
        _ -> false
      end
  end

  defp copies_of(home) do
    with {:ok, raw} <- File.read(Path.join(home, "config.json")),
         {:ok, %{"copies" => copies}} when is_binary(copies) <- Jason.decode(raw) do
      copies
    else
      _ -> folder(home)
    end
  end

  defp settings!(home) do
    base = %{"home" => home, "copies" => folder(home), "keep" => @keep}

    if File.exists?(Path.join(home, "config.json")),
      do: Map.merge(base, Install.load!(home)),
      else: base
  end

  defp failed(why) do
    Logger.error("Nightly copy: not made: " <> why)
    exit({:shutdown, :failed})
  end

  defp names(folder), do: with({:ok, names} <- File.ls(folder), do: names, else: (_ -> []))

  defp settled?(home),
    do: not Enum.any?(~w(setup.code RESTORE), &File.exists?(Path.join([home, "state/data", &1])))
end

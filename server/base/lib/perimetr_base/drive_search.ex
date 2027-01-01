defmodule PerimetrBase.DriveSearch do
  @moduledoc false
  # Reads the text of documents for the search, one file at a time and with rests in
  # between. What has to be read follows from the files, see PerimetrDrive.Search, so
  # nothing gets lost with a restart, an update or a restored copy.
  #
  # A crash here would restart the whole site. So each file is read by a process of
  # its own, and whatever happens to it, to the engine or to the database, this one
  # only waits and tries again.
  use GenServer
  require Logger
  alias PerimetrBase.{DB, Drive, DriveSpace, Gate, Repo}
  alias PerimetrDrive.Search

  # In milliseconds: between two looks for new files, and for reading one of them.
  @pause 3_000
  @longest 30_000
  @time 120_000
  # Before a failed file is tried again, in seconds.
  @again 300
  # The known files are read before looking again, but not longer than this: a document
  # that was just saved comes before the thousands of an old archive.
  @batch 20
  @valid 5_000
  @rest 500
  # Of the memory of the reading process, with everything it holds.
  @memory 768 * 1_048_576

  def start_link(_), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)

  ## Storage

  # All of it is made from the files. So whatever does not fit is dropped and made
  # again, instead of refusing to start: tables of another release, or the empty ones
  # that remain when the data moves to another computer.
  def open!(db, fresh, digest) do
    schema = DB.search_schema!(db)
    ddl = Search.ddl(schema)

    unless not fresh and kept?(db, schema, digest.(ddl, schema)) do
      DB.run(db, "DROP SCHEMA IF EXISTS #{schema} CASCADE")
      DB.run(db, "CREATE SCHEMA #{schema}")
      ddl |> String.split(";") |> Enum.each(&DB.run(db, &1))
      1 = DB.run(db, "INSERT INTO #{schema}.installation VALUES (1,$1)", [digest.(ddl, schema)])
    end

    # Files that were in work when the service stopped do not have to wait.
    DB.run(db, "UPDATE #{schema}.files SET due=clock_timestamp() WHERE state='working'")
    :ok
  end

  defp kept?(db, schema, digest) do
    DB.one(db, "SELECT 1 FROM pg_tables WHERE schemaname=$1 AND tablename='installation'", [
      schema
    ]) != nil and
      match?(
        [%{"id" => 1, "schema_digest" => ^digest}],
        DB.rows(db, "SELECT * FROM #{schema}.installation")
      )
  end

  ## Finding

  @doc "See `PerimetrDrive.find/5`."
  def find(session, question, page \\ 1) do
    index = %{schema: DB.search_schema!(Repo), kinds: reader().all_kinds()}
    PerimetrDrive.find(Drive.handle(), session, index, question, page)
  end

  ## The queue

  @impl true
  def init(_) do
    if Gate.drive?() do
      Process.flag(:trap_exit, true)
      send(self(), :look)
      {:ok, %{files: [], until: 0, work: nil, failing: false}}
    else
      :ignore
    end
  end

  @impl true
  def handle_info(:look, %{work: nil} = s) do
    began = now()

    # Whatever breaks here: names can still be searched, and the site goes on.
    result =
      case guarded(fn -> next(s) end) do
        {:ok, result} -> result
        :error -> {nil, %{s | files: [], failing: tell(s.failing, :queue)}}
      end

    case result do
      {nil, s} ->
        # In a very large Drive already the look itself takes time.
        rest = min(30 * (now() - began), @longest)
        Process.send_after(self(), :look, max(setting(:pause, @pause), rest))
        {:noreply, s}

      {file, s} ->
        {:noreply, %{s | work: start(file)}}
    end
  end

  def handle_info({:EXIT, pid, reason}, %{work: %{pid: pid} = work} = s) do
    Process.cancel_timer(work.timer)

    failing =
      case reason do
        :normal -> false
        # The file has its attempt counted already and becomes due later.
        _ -> tell(s.failing, reason)
      end

    # At most half of the time is spent on reading.
    rest = if reason == :normal, do: min(now() - work.began, @rest), else: @rest
    Process.send_after(self(), :look, min(rest, setting(:pause, @pause)))
    {:noreply, %{s | work: nil, failing: failing}}
  end

  def handle_info({:late, pid}, %{work: %{pid: pid}} = s) do
    Process.exit(pid, :kill)
    {:noreply, s}
  end

  def handle_info(_, s), do: {:noreply, s}

  # The interrupted file is not to blame for the end of the service.
  @impl true
  def terminate(_, %{work: %{pid: pid, file: file}}) do
    Process.exit(pid, :kill)

    receive do
      {:EXIT, ^pid, _} -> :ok
    after
      1_000 -> :ok
    end

    guarded(fn -> Search.release(query(), DB.search_schema!(Repo), file) end)
  end

  def terminate(_, _), do: :ok

  defp next(s) do
    kinds = reader().kinds()

    cond do
      kinds == [] or not space?() ->
        {nil, %{s | files: []}}

      s.files != [] and now() < s.until ->
        [file | rest] = s.files
        {file, %{s | files: rest}}

      true ->
        case due(kinds) do
          [file | rest] -> {file, %{s | files: rest, until: now() + @valid}}
          [] -> {nil, %{s | files: []}}
        end
    end
  end

  defp due(kinds) do
    org = DB.schema!(Repo)
    schema = DB.search_schema!(Repo)
    {:ok, files} = Repo.transact(fn -> {:ok, Search.due(query(), schema, org, kinds, @batch)} end)
    files
  end

  # The words of a document need up to a few times its text.
  defp space?, do: DriveSpace.enough?(64 * 1_048_576)

  defp start(file) do
    pid = spawn_link(fn -> quietly(fn -> work(file) end) end)
    timer = Process.send_after(self(), {:late, pid}, setting(:time, @time))
    %{pid: pid, file: file, timer: timer, began: now()}
  end

  # The journal gets the kind of a failure only. Its message may have the text of a
  # document in it.
  defp quietly(fun) do
    fun.()
  rescue
    error -> exit({:failed, error.__struct__})
  catch
    _, _ -> exit(:failed)
  end

  defp work(file) do
    Process.flag(:priority, :low)

    Process.flag(:max_heap_size, %{
      size: div(@memory, :erlang.system_info(:wordsize)),
      kill: true,
      error_logger: false,
      include_shared_binaries: true
    })

    schema = DB.search_schema!(Repo)

    if Search.claim(query(), schema, file, setting(:again, @again)) do
      case read(file) do
        # Another attempt may help: the row stays as it is.
        {:error, :failed} -> :ok
        {:error, :damaged} -> put(schema, file, {:error, :failed})
        result -> put(schema, file, result)
      end
    else
      Logger.warning("Drive search: a document cannot be read, its name can still be found")
      put(schema, file, {:error, :failed})
    end
  end

  defp read(file) do
    if file.size > reader().limit(),
      do: {:error, :large},
      else: reader().read(file.kind, Search.bytes(query(), file))
  end

  # After a power cut the last files are simply read again. So the disk does not have
  # to confirm each of them.
  defp put(schema, file, result) do
    {:ok, :ok} =
      Repo.transact(
        fn ->
          DB.run(Repo, "SET LOCAL synchronous_commit=off")
          {:ok, Search.put(query(), schema, file, result)}
        end,
        timeout: 60_000
      )
  end

  defp query, do: fn sql, args -> Repo.query!(sql, args, log: false, timeout: 60_000) end

  defp guarded(fun) do
    {:ok, fun.()}
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  # Once, not for every file while something is broken.
  defp tell(false, reason) do
    reason =
      if match?({:failed, _}, reason), do: inspect(elem(reason, 1)), else: reason_name(reason)

    Logger.warning("Drive search: reading a document failed (#{reason}), it will be tried again")
    true
  end

  defp tell(true, _), do: true

  defp reason_name(reason) when reason in [:queue, :killed, :failed], do: reason
  defp reason_name(_), do: "stopped"

  # A module with `limit/0`, `kinds/0`, `all_kinds/0` and `read/2`, see
  # PerimetrCloud.Office.Text.
  defp reader do
    :perimetr_base
    |> Application.fetch_env!(:cloud)
    |> Keyword.get(:text, PerimetrCloud.Office.Text)
  end

  defp setting(key, default), do: Keyword.get(settings(), key, default)
  defp settings, do: Application.get_env(:perimetr_base, :drive_search, [])
  defp now, do: System.monotonic_time(:millisecond)
end

defmodule PerimetrBase.DriveSpace do
  @moduledoc false
  # Keeps a reserve on the disk of the database. PostgreSQL does not survive a full
  # disk: when its log cannot grow it stops, and starts only after space was freed.
  # Unconfirmed edits of documents are kept outside the database and need up to
  # half of this reserve, see PerimetrCloud.Office.Pending.
  #
  # Uploads that nobody finishes are deleted when somebody begins another one. Nobody may do
  # that for days, so this happens from time to time as well.
  use GenServer
  require Logger

  @reserve 512 * 1_048_576
  # A new measurement at most once in this time, in milliseconds.
  @fresh 1_000
  @clean 600_000

  def start_link(dir), do: GenServer.start_link(__MODULE__, dir, name: __MODULE__)

  @doc "Whether so many new bytes leave the reserve free. Unknown space is no refusal."
  def enough?(bytes) do
    case GenServer.call(__MODULE__, :free, 10_000) do
      nil -> true
      free -> free - bytes >= reserve()
    end
  catch
    :exit, _ -> true
  end

  defp reserve, do: Application.get_env(:perimetr_base, :drive_reserve, @reserve)

  # The database lies beside the data folder of the site, perhaps on a disk of its own.
  @impl true
  def init(dir) do
    db = Path.join(Path.dirname(dir), "db")
    Process.send_after(self(), :clean, @clean)
    {:ok, %{dir: if(File.dir?(db), do: db, else: dir), at: nil, free: nil, low: false}}
  end

  @doc "Deletes the uploads that have expired."
  def clean do
    if PerimetrBase.Gate.drive?(), do: PerimetrDrive.clean(PerimetrBase.Drive.handle())
    :ok
  end

  @impl true
  def handle_call(:free, _, s) do
    now = System.monotonic_time(:millisecond)

    s =
      if s.at && now - s.at < @fresh,
        do: s,
        else: tell(%{s | at: now, free: measure(s.dir)})

    {:reply, s.free, s}
  end

  # It may take a while, and others ask for the space meanwhile. Whatever goes wrong is tried
  # again the next time.
  @impl true
  def handle_info(:clean, s) do
    spawn_monitor(fn ->
      try do
        clean()
      catch
        kind, _ -> Logger.warning("Drive: unfinished uploads were not deleted: #{kind}")
      end
    end)

    {:noreply, s}
  end

  def handle_info({:DOWN, _, _, _, _}, s) do
    Process.send_after(self(), :clean, @clean)
    {:noreply, s}
  end

  def handle_info(_, s), do: {:noreply, s}

  defp tell(s) do
    low = s.free != nil and s.free < reserve()

    cond do
      low and not s.low ->
        Logger.error("Drive: only #{div(s.free, 1_048_576)} MB free, new files are refused")

      s.low and not low ->
        Logger.notice("Drive: enough free space again, new files are accepted")

      true ->
        :ok
    end

    %{s | low: low}
  end

  defp measure(dir) do
    PerimetrCloud.System.free!(dir)
  rescue
    _ -> nil
  end
end

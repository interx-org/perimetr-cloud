defmodule PerimetrBase.DriveSpace do
  @moduledoc false
  # Keeps a reserve on the disk of the database. PostgreSQL does not survive a full
  # disk: when its log cannot grow it stops, and starts only after space was freed.
  # Unconfirmed edits of documents are kept outside the database and need up to
  # half of this reserve, see PerimetrCloud.Office.Pending.
  use GenServer
  require Logger

  @reserve 512 * 1_048_576
  # A new measurement at most once in this time, in milliseconds.
  @fresh 1_000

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
    {:ok, %{dir: if(File.dir?(db), do: db, else: dir), at: nil, free: nil, low: false}}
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

  @impl true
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
    with {:unix, :linux} <- :os.type(),
         args = ["-B1", "--output=avail", "--", dir],
         {output, 0} <- PerimetrCloud.System.run("df", args, timeout: 5_000),
         [_, value] <- String.split(output, "\n", trim: true),
         {free, ""} <- value |> String.trim() |> Integer.parse() do
      free
    else
      _ -> nil
    end
  end
end

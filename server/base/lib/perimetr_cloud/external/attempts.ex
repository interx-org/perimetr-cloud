defmodule PerimetrCloud.External.Attempts do
  @moduledoc """
  Limits how fast somebody outside can guess passwords, apart from the sign-in of the office.

  What counts are failures, by login and by address:

  * one login from one address: 5 in a minute and 10 in ten minutes;
  * one login from everywhere: 20 in ten minutes, of which one address makes up 5 at most.
    So nobody closes a login from a single address, but whoever has several still can. The
    address comes from the server in the internet, so this one holds even if that server lies;
  * one address with 30 different logins in ten minutes guesses. From there each login has
    only 2 failures in ten minutes. It is not closed: other people may sit behind the same
    address, and whoever knows their password still comes in.

  A browser in which this person has signed in before is `known` and counts by itself, so
  nobody can keep them out by guessing. Whether a login exists changes nothing here.

  A password takes a good part of a second to check. Of strangers at most two are checked at
  a time, and of known browsers one more, so that guessing never takes the whole processor
  from the office. An address has one of these places at most, a known browser that of its
  login, and whose turn was the longest ago comes next. So whoever holds many requests waits
  for themselves and not the others for them.
  """
  use GenServer

  @short 60
  @long 600
  @pair 5
  @pair_long 10
  @login 20
  @logins 30
  @guess 2
  # Failures that are remembered. Three checks at a time cannot make more in ten minutes.
  @remembered 20_000

  @strangers 2
  @known 1
  # Who waits for a check: behind one address, and all together.
  @line 40
  @waiting 200
  @patience 10_000

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  The answer of `check`, `{:ok, _}` or `{:error, _}`, if it may be asked now. Otherwise
  `{:wait, seconds, first}`: the first refusal of a login in a while is worth a note.
  `known` names the browser if it proved that this login was used in it.
  """
  def run(login, address, known, check) do
    address = network(address)
    line = if known, do: {:known, login}, else: address
    entry = %{login: login, address: address, known: known, line: line}

    case GenServer.call(__MODULE__, {:begin, entry}, 3 * @patience) do
      {:go, ref} ->
        try do
          result = check.()
          GenServer.cast(__MODULE__, {:done, ref, match?({:ok, _}, result)})
          result
        catch
          kind, error ->
            GenServer.cast(__MODULE__, {:done, ref, false})
            :erlang.raise(kind, error, __STACKTRACE__)
        end

      wait ->
        wait
    end
  end

  @doc "The login has a new password. What was guessed about the old one counts no more."
  def forget(login), do: GenServer.cast(__MODULE__, {:forget, login})

  @doc "The address itself, if it is one of the old kind written as one of the new kind."
  def plain({0, 0, 0, 0, 0, 0xFFFF, _, _} = mapped), do: :inet.ipv4_mapped_ipv6_address(mapped)
  def plain(address), do: address

  # One subscriber has many addresses of the new kind.
  defp network(address) do
    case plain(address) do
      {a, b, c, d, _, _, _, _} -> {a, b, c, d}
      address -> address
    end
  end

  @impl true
  def init(opts) do
    now = opts[:now] || fn -> System.monotonic_time(:second) end
    # `served` has the turns of the lines that wait or are checked now.
    {:ok, %{now: now, failed: [], running: %{}, waiting: [], served: %{}, turn: 1, told: %{}}}
  end

  @impl true
  def handle_call({:begin, entry}, from, s) do
    now = s.now.()
    s = %{s | failed: Enum.filter(s.failed, &(&1.at > now - @long))}

    case refused(s.failed, entry, now) do
      nil ->
        {:noreply, s |> wait(from, entry) |> next()}

      seconds ->
        {first, s} = told(s, entry.login, now)
        {:reply, {:wait, seconds, first}, s}
    end
  end

  @impl true
  def handle_cast({:done, ref, passed}, s) do
    Process.demonitor(ref, [:flush])
    {:noreply, ended(s, ref, passed)}
  end

  def handle_cast({:forget, login}, s) do
    failed = Enum.reject(s.failed, &(&1.login == login))
    {:noreply, %{s | failed: failed, told: Map.delete(s.told, login)}}
  end

  @impl true
  def handle_info({:DOWN, ref, _, _, _}, s), do: {:noreply, ended(s, ref, false)}

  def handle_info({:late, from}, s) do
    {late, waiting} = Enum.split_with(s.waiting, &(elem(&1, 0) == from))
    if late != [], do: sent_away(from)
    {:noreply, %{s | waiting: waiting}}
  end

  def handle_info(_, s), do: {:noreply, s}

  ## Whose turn it is

  # The newest come first in the list. If all places are taken, the longest line gives one.
  defp wait(s, from, %{line: line} = entry) do
    lines = Enum.frequencies_by(s.waiting, fn {_, waiting} -> waiting.line end)
    own = Map.get(lines, line, 0)
    {longest, most} = Enum.max_by(lines, &elem(&1, 1), fn -> {nil, 0} end)

    cond do
      own >= @line or (length(s.waiting) >= @waiting and most <= own) ->
        sent_away(from)
        s

      length(s.waiting) >= @waiting ->
        newest = Enum.find(s.waiting, fn {_, waiting} -> waiting.line == longest end)
        sent_away(elem(newest, 0))
        queue(%{s | waiting: List.delete(s.waiting, newest)}, from, entry)

      true ->
        queue(s, from, entry)
    end
  end

  defp queue(s, from, entry) do
    Process.send_after(self(), {:late, from}, @patience)
    %{s | waiting: [{from, entry} | s.waiting]}
  end

  defp sent_away(from), do: GenServer.reply(from, {:wait, 5, false})

  defp next(s) do
    busy = MapSet.new(s.running, fn {_, entry} -> entry.line end)
    {known, strangers} = Enum.split_with(Map.values(s.running), & &1.known)
    free = %{true: length(known) < @known, false: length(strangers) < @strangers}

    s.waiting
    |> Enum.reverse()
    |> Enum.filter(fn {_, e} -> free[e.known != nil] and e.line not in busy end)
    |> Enum.min_by(fn {_, e} -> Map.get(s.served, e.line, 0) end, fn -> nil end)
    |> case do
      nil -> %{s | served: Map.take(s.served, lines(s))}
      {from, entry} = chosen -> s |> turn(chosen, from, entry) |> next()
    end
  end

  defp lines(s),
    do: Enum.map(s.waiting, &elem(&1, 1).line) ++ Enum.map(s.running, &elem(&1, 1).line)

  defp turn(s, chosen, from, entry) do
    now = s.now.()
    s = %{s | waiting: List.delete(s.waiting, chosen)}

    # Others with the same login may have failed since.
    case refused(s.failed, entry, now) do
      nil ->
        {ref, s} = begin(s, entry, from, now)
        GenServer.reply(from, {:go, ref})
        %{s | served: Map.put(s.served, entry.line, s.turn), turn: s.turn + 1}

      seconds ->
        {first, s} = told(s, entry.login, now)
        GenServer.reply(from, {:wait, seconds, first})
        s
    end
  end

  # It counts as a failure until it has succeeded: many at once are no way around.
  defp begin(s, entry, {pid, _}, now) do
    ref = Process.monitor(pid)
    failed = [Map.merge(entry, %{at: now, ref: ref}) | s.failed] |> Enum.take(@remembered)
    {ref, %{s | failed: failed, running: Map.put(s.running, ref, entry)}}
  end

  defp ended(s, ref, passed) do
    {entry, running} = Map.pop(s.running, ref)

    # Whoever knows the password has made the typing errors before it.
    failed =
      if passed and entry != nil,
        do: Enum.reject(s.failed, &(&1.ref == ref or own?(&1, entry))),
        else: s.failed

    next(%{s | running: running, failed: failed})
  end

  defp own?(one, other), do: Map.take(one, Map.keys(other)) == other

  ## What counts

  # Nil, or how long to wait.
  defp refused(failed, %{login: login, address: address, known: known}, now) do
    mine =
      if known,
        do: Enum.filter(failed, &(&1.login == login and &1.known == known)),
        else: Enum.filter(failed, &(&1.login == login and &1.known == nil))

    here = if known, do: mine, else: Enum.filter(mine, &(&1.address == address))
    recent = Enum.count(here, &(&1.at > now - @short))

    cond do
      everywhere(mine) >= @login or length(here) >= @pair_long -> @long
      length(here) >= @guess and known == nil and guessing?(failed, address) -> @long
      recent >= @pair -> @short
      true -> nil
    end
  end

  defp everywhere(failed) do
    failed
    |> Enum.frequencies_by(& &1.address)
    |> Enum.reduce(0, fn {_, count}, sum -> sum + min(count, @pair) end)
  end

  defp guessing?(failed, address) do
    logins = for %{address: ^address, known: nil, login: login} <- failed, uniq: true, do: login
    length(logins) >= @logins
  end

  defp told(s, login, now) do
    told = Map.filter(s.told, fn {_, at} -> at > now - @short end)

    if told[login],
      do: {false, %{s | told: told}},
      else: {true, %{s | told: Map.put(told, login, now)}}
  end
end

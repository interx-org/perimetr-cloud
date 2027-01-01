defmodule PerimetrCloud.Office.Rooms do
  @moduledoc """
  Finds the room for a browser session, for an engine callback or for a grant.

  Every function answers with a refusal if the room does not exist any more.
  """
  alias PerimetrCloud.Office
  alias PerimetrBase.{I18n, Locale}
  alias PerimetrCloud.Office.{Engine, Http, Jwt, Legacy, Room}
  require Logger

  @registry Office.Registry
  @supervisor Office.RoomSupervisor

  ## For the browser

  @doc """
  Opens a document: `{:ok, session, config}`, or why not. The grant of an employee is worth
  nothing at the address for people outside, and theirs nothing at that of the office.
  """
  def start(cap, outside) do
    # The Drive knows the file of a grant. The room asks again before it opens.
    with false <- draining?(),
         {:ok, %{id: file, external: ^outside}} <- Office.drive().(:info, cap, %{}) do
      open(file, cap, 3)
    else
      _ -> {:error, :unavailable}
    end
  end

  @doc """
  Makes a file of the new format beside the old one that this session reads, and
  opens it: `{:ok, session, config}` or `{:error, answer}` for the page.
  """
  def convert(sid, macros) do
    drive = Office.drive()

    with {:ok, cap} <- ask({:session, sid}, {:grant, sid}),
         {:ok, info} <- drive.(:info, cap, %{}) do
      text = fn key, values ->
        lang = info[:lang] || "ru"
        key = if String.contains?(key, "."), do: key, else: "docs.old_" <> key
        key = I18n.key(key, info.external)
        Locale.with_locale({lang, lang}, fn -> I18n.t(key, values) end)
      end

      case Legacy.make(drive, cap, macros) do
        {:ok, new} ->
          name = %{"name" => new.name}

          with {:ok, session, config} <- follow(drive, cap, info.external, 10) do
            farewell(sid)
            note = text.(if(new.made, do: "made", else: "opened"), name)
            {:ok, session, Map.put_new(config, :note, note)}
          else
            # The file is there, and the button is the way to it.
            {:error, reason} ->
              why =
                if match?({:occupied, _}, reason), do: " " <> text.("busy_file", %{}), else: ""

              note = text.(if(new.made, do: "made", else: "has"), name) <> why
              {:error, %{note: note, label: text.("open", name)}}
          end

        {:error, :macros} ->
          {:error, %{note: text.("macros", %{}), label: text.("agree", %{}), macros: true}}

        {:error, :large} ->
          {:error, %{note: text.("large", %{"size" => div(Legacy.limit(), 1_048_576)})}}

        {:error, :too_many} ->
          limit = %{"limit" => PerimetrDrive.max_children()}
          {:error, %{note: text.("drive.folder_full", limit)}}

        {:error, :no_space} ->
          {:error, %{note: text.("drive.no_space", %{})}}

        {:error, reason} ->
          {:error, %{note: text.(to_string(reason), %{})}}
      end
    else
      _ -> :error
    end
  end

  # A second person waits until the editor of the first one is connected.
  defp follow(drive, cap, outside, tries) do
    with {:ok, %{cap: next}} <- drive.(:follow, cap, %{}),
         {:error, :unavailable} when tries > 1 <- start(next, outside) do
      Process.sleep(2_000)
      follow(drive, cap, outside, tries - 1)
    end
  end

  @doc """
  The person outside whose session this is as `{client, person}`, for `Places`, and `nil` for
  any other. Asks for no rights.
  """
  def outsider(sid) do
    case Registry.lookup(@registry, {:session, sid}) do
      [{_, person}] -> person
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc "Whether this is the session of an employee."
  def employee?(sid), do: known?(sid) and outsider(sid) == nil

  @doc "Whether there is such a session."
  def known?(sid) do
    Registry.lookup(@registry, {:session, sid}) != []
  rescue
    ArgumentError -> false
  end

  @doc "Whether this file is open in the editor, or was just now."
  def open?(file) do
    Registry.lookup(@registry, {:file, file}) != []
  rescue
    # Without the editor.
    ArgumentError -> false
  end

  @doc "The records of `Pending` that open documents of this file still work with."
  def held(file) do
    case ask({:file, file}, :held) do
      held when is_list(held) -> held
      _ -> []
    end
  end

  @doc """
  Opens the document of a page once more, whose editor never came to life: a new session and
  its configuration, or why not.
  """
  def again(sid) do
    if draining?(),
      do: {:error, :unavailable},
      else: ask({:session, sid}, {:again, sid}, 180_000)
  end

  def auth(sid), do: ask({:session, sid}, {:auth, sid})
  def changed(sid), do: ask({:session, sid}, {:changed, sid}) == true
  def farewell(sid), do: ask({:session, sid}, {:farewell, sid})
  def notice(sid), do: page(ask({:session, sid}, {:notice, sid}))
  def save_now(sid), do: page(ask({:session, sid}, {:save_now, sid}))

  def labels(sid),
    do:
      with(
        labels when is_map(labels) <- ask({:session, sid}, {:labels, sid}),
        do: labels,
        else: (_ -> nil)
      )

  def socket(key), do: ask({:room, key}, {:socket, key, self()})

  @doc """
  Somebody outside may see less now, or more. Every open connection asks for its right at
  once instead of with the next message, and a document that is open with real names ends if
  they could see it. Call it inside the transaction: all of them wait for its end.
  """
  def recheck do
    pids = Registry.select(@registry, [{{{:relay, :"$1"}, :_, :_}, [], [:"$1"]}])
    for pid <- pids, do: send(pid, :check)
    for pid <- files(), do: send(pid, :shared)
    :ok
  rescue
    # Without the editor.
    ArgumentError -> :ok
  end

  ## For the engine

  def tagged?(key, tag), do: ask({:room, key}, {:tagged, key, tag}) == true
  def ext(key), do: ask({:room, key}, {:ext, key})
  def source(key), do: ask({:room, key}, {:source, key})
  def read(key, version, offset), do: ask({:room, key}, {:read, key, version, offset})
  def export(key, export), do: ask({:room, key}, {:export, key, export}, :infinity)
  def unsaved(key, nonce), do: ask({:room, key}, {:unsaved, key, nonce})
  def done(key), do: ask({:room, key}, {:done, key})
  def left(key, gone, stay), do: ask({:room, key}, {:left, key, gone, stay})

  @doc "The engine ended. Every open page is told; what we hold is kept."
  def engine_lost, do: for(pid <- files(), do: send(pid, :engine_lost))

  @doc "Refuses new documents and waits until the open ones are saved."
  def drain(limit \\ 20_000) do
    :persistent_term.put({__MODULE__, :draining}, true)
    settle(System.monotonic_time(:millisecond) + limit)
  after
    :persistent_term.erase({__MODULE__, :draining})
  end

  @doc "Whether every edit is on the Drive."
  def saved?, do: Enum.all?(files(), &(call(&1, :drain, 5_000) in [true, :gone]))

  defp draining?, do: :persistent_term.get({__MODULE__, :draining}, false)

  defp settle(until) do
    left = for pid <- files(), call(pid, :drain, 15_000) == false, do: pid

    cond do
      left == [] ->
        Logger.info("Docs: every open document is saved")

      System.monotonic_time(:millisecond) >= until ->
        Logger.warning("Docs: stopping with unconfirmed edits in #{length(left)} documents")
        :timeout

      true ->
        Process.sleep(250)
        settle(until)
    end
  end

  defp files,
    do: Registry.select(@registry, [{{{:file, :_}, :"$1", :_}, [], [:"$1"]}])

  # The process of a file ends when nothing is left in it, perhaps just now.
  defp open(_, _, 0), do: {:error, :unavailable}

  defp open(file, cap, tries) do
    options = %{
      file: file,
      state: Office.state(),
      base: Office.drive(),
      engine: &engine/0,
      force_save: &force_save/2,
      departure: &departure/3
    }

    pid =
      find({:file, file}) ||
        case DynamicSupervisor.start_child(@supervisor, {Room, options}) do
          {:ok, pid} -> pid
          {:error, {:already_started, pid}} -> pid
        end

    case call(pid, {:start, cap}, 180_000) do
      :gone -> open(file, cap, tries - 1)
      :error -> {:error, :unavailable}
      answer -> answer
    end
  catch
    # The whole editor side is stopping.
    :exit, _ -> {:error, :unavailable}
  end

  defp find(name) do
    case Registry.lookup(@registry, name) do
      [{pid, _}] -> pid
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp ask(name, request, timeout \\ 60_000) do
    if pid = find(name),
      do: with(:gone <- call(pid, request, timeout), do: :error),
      else: :error
  end

  defp call(pid, request, timeout) do
    GenServer.call(pid, request, timeout)
  catch
    :exit, {reason, _} when reason in [:noproc, :normal] -> :gone
    :exit, _ -> :error
  end

  defp page(status) when is_binary(status), do: status
  defp page(_), do: "denied"

  defp engine do
    case {Engine.current(), Engine.status()} do
      {{:ok, engine}, _} -> {:ok, %{config: &sign(engine, &1, &2, &3)}}
      {_, {:failed, _}} -> {:error, :stopped}
      _ -> {:error, :unavailable}
    end
  end

  defp sign(engine, config, key, tag) do
    config =
      put_in(
        config.document[:url],
        "#{engine.inside}/in/#{key}/#{tag}.#{config.document.fileType}"
      )

    config = put_in(config.editorConfig[:callbackUrl], "#{engine.inside}/out/#{key}/#{tag}")
    claims = Map.put(config, :exp, System.os_time(:second) + 600)
    Map.put(config, :token, Jwt.sign(claims, engine.key))
  end

  @doc """
  Asks the engine to export a document now. `:none` means that it has nothing
  newer than its last export. After `:unknown` it may still have accepted.
  """
  def force_save(key, nonce) do
    command = %{c: "forcesave", key: key, userdata: nonce}

    with {:ok, engine} <- Engine.current(),
         claims = %{payload: command, exp: System.os_time(:second) + 60},
         headers = [
           {"content-type", "application/json"},
           {"authorization", "Bearer " <> Jwt.sign(claims, engine.key)}
         ],
         {:ok, 200, _, body} <-
           Http.request(engine.socket, "POST", "/command", headers, Jason.encode!(command),
             limit: 65_536
           ),
         {:ok, %{"error" => code}} <- Jason.decode(body) do
      case code do
        0 -> :sent
        4 -> :none
        _ -> :refused
      end
    else
      _ -> :unknown
    end
  end

  @doc """
  One of two editors left. Asks for an export that proves their work is stored.
  Acceptance of the command is no proof, only its callback is.
  """
  def departure(room, key, nonce, ask \\ &force_save/2, pause \\ &Process.sleep/1) do
    wait_for_slot(room, key, nonce, pause)
    result = ask_for_proof(room, key, nonce, ask, pause, [0, 2_000, 5_000])
    if result != :gone, do: call(room, {:handoff_pending, key, nonce, result == :none}, 60_000)
  end

  defp wait_for_slot(room, key, nonce, pause) do
    if call(room, {:checkpoint, key, nonce}, 60_000) == :wait do
      pause.(200)
      wait_for_slot(room, key, nonce, pause)
    end
  end

  defp ask_for_proof(_, _, _, _, _, []), do: :refused

  defp ask_for_proof(room, key, nonce, ask, pause, [delay | rest]) do
    if delay > 0, do: pause.(delay)

    if call(room, {:checkpoint, key, nonce}, 60_000) in [:ask, :wait] do
      case ask.(key, nonce) do
        :none ->
          :none

        :sent ->
          pause.(25_000)
          if call(room, {:checkpoint, key, nonce}, 60_000) == :gone, do: :gone, else: :sent

        _ ->
          ask_for_proof(room, key, nonce, ask, pause, rest)
      end
    else
      :gone
    end
  end
end

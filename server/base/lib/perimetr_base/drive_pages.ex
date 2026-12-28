defmodule PerimetrBase.DrivePages do
  @moduledoc """
  Pages of files in the window of the desktop program.

  The program holds the token of a computer, the site knows only browser sessions,
  and neither works for the other. The program therefore asks for a grant, a code
  for one file that works once and for a minute, and its window exchanges the grant
  for a key of its own. The key opens only the pages of DriveFiles: that file, and
  those that the server itself has offered on the way, a copy after a conflict or
  the pictures beside a picture.

  A key gives no rights. Every request goes on with the sign-in of the computer and
  ends together with it. Keys stay in this process, one per computer.
  """
  use GenServer
  alias PerimetrBase.Password

  @grant 60
  # An open window may be left alone over a weekend and longer.
  @idle 7 * 86_400

  def start_link(_), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)

  @doc "A grant for one file. It replaces the one before it."
  def issue(token, id, locale), do: GenServer.call(__MODULE__, {:issue, token, id, locale})

  @doc "`{:ok, key, page}` for a grant, once. The page opened before it ends."
  def redeem(grant), do: GenServer.call(__MODULE__, {:redeem, grant})

  @doc "The token behind a key, if the file has been offered to it."
  def token(key, id), do: GenServer.call(__MODULE__, {:token, key, id})

  @doc "The page may go on to these files."
  def offer(key, ids), do: GenServer.call(__MODULE__, {:offer, key, ids})

  @impl true
  def init(_), do: {:ok, %{grants: %{}, pages: %{}}}

  @impl true
  def handle_call({:issue, token, id, locale}, _, s) do
    grant = Password.token()
    page = %{token: token, id: id, locale: locale, until: now() + @grant}
    grants = s.grants |> without(token) |> Map.put(Password.digest(grant), page)
    {:reply, {:ok, grant}, %{s | grants: grants}}
  end

  def handle_call({:redeem, grant}, _, s) do
    {page, grants} = Map.pop(s.grants, Password.digest(grant))
    s = %{s | grants: grants}

    if page != nil and page.until > now() do
      key = Password.token()
      open = %{token: page.token, ids: MapSet.new([page.id]), until: now() + @idle}
      pages = s.pages |> without(page.token) |> Map.put(Password.digest(key), open)
      {:reply, {:ok, key, page}, %{s | pages: pages}}
    else
      {:reply, :error, s}
    end
  end

  def handle_call({:token, key, id}, _, s) do
    digest = Password.digest(key)

    case s.pages do
      %{^digest => page} ->
        cond do
          page.until <= now() -> {:reply, {:error, :forbidden}, s}
          id not in page.ids -> {:reply, {:error, :not_found}, s}
          true -> {:reply, {:ok, page.token}, put_in(s.pages[digest].until, now() + @idle)}
        end

      _ ->
        {:reply, {:error, :forbidden}, s}
    end
  end

  def handle_call({:offer, key, ids}, _, s) do
    digest = Password.digest(key)

    if is_map_key(s.pages, digest),
      do: {:reply, :ok, update_in(s.pages[digest].ids, &Enum.into(ids, &1))},
      else: {:reply, :ok, s}
  end

  # Grants, keys and tokens never reach a log.
  @impl true
  def format_status(status) do
    Map.new(status, fn
      {key, _} when key in [:state, :message] -> {key, :redacted}
      other -> other
    end)
  end

  # Of this computer, and everything that has expired.
  defp without(entries, token) do
    now = now()
    Map.reject(entries, fn {_, e} -> e.token == token or e.until <= now end)
  end

  defp now, do: System.monotonic_time(:second)
end

defmodule PerimetrCloud.Office.Result do
  @moduledoc """
  Reads one finished export from the engine, whole, before anything is published.

  Only an interrupted read is repeated. A refusal or an odd answer is final.
  """
  alias PerimetrCloud.Office.{Http, Pending}

  @read 40_000
  # A peer that trickles is never silent, so the first attempt also has an end.
  @whole 300_000
  @window 120_000
  @retries 2

  @doc """
  The path of a result link, if it names exactly this document and our engine. Its
  name there is one of `origins`, the addresses that browsers reach it by.
  """
  def path(link, origins, key) do
    uri = URI.parse(link)
    path = URI.decode(uri.path || "")
    base = "#{uri.scheme}://#{uri.authority}"

    if base in ["http://127.0.0.1", "http://localhost" | List.wrap(origins)] and
         uri.fragment == nil and
         path =~ ~r{\A/cache/files/data/#{Regex.escape(key)}(?:_[a-zA-Z0-9_-]+)?/} and
         not String.contains?(path, ["..", "\\", "%", <<0>>]) and
         String.printable?(link),
       do: {:ok, "#{uri.path}?#{uri.query}"},
       else: :error
  rescue
    ArgumentError -> :error
  end

  def read(socket, path, opts \\ []) do
    attempt(socket, path, nil, 0, Map.new(opts))
  end

  defp attempt(_, _, _, tries, _) when tries > @retries, do: {:error, :interrupted}

  defp attempt(socket, path, until, tries, opts) do
    limits = [
      limit: Pending.max(),
      timeout: opts[:read] || @read,
      until: until || now() + (opts[:whole] || @whole)
    ]

    case Http.request(socket, "GET", path, [], nil, limits) do
      {:ok, 200, headers, data} ->
        with {:ok, size} <- size(headers),
             true <- size == byte_size(data),
             do: {:ok, data},
             else: (_ -> {:error, :refused})

      {:error, :interrupted} ->
        until = until || now() + (opts[:window] || @window)
        attempt(socket, path, until, tries + 1, opts)

      _ ->
        {:error, :refused}
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp size(headers) do
    with [] <- Http.header(headers, "transfer-encoding"),
         [value] <- Http.header(headers, "content-length"),
         true <- value =~ ~r/\A[1-9][0-9]{0,9}\z/,
         do: {:ok, String.to_integer(value)}
  end
end

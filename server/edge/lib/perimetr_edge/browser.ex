defmodule PerimetrEdge.Browser do
  @moduledoc "One connection of a browser and the one to Perimetr that it got."
  alias PerimetrEdge.Links

  # A browser that connects and says nothing costs Perimetr nothing.
  @silence 15_000

  @page """
  <!doctype html><html lang="ru"><meta charset="utf-8">\
  <meta name="viewport" content="width=device-width,initial-scale=1">\
  <title>Облако временно недоступно</title>\
  <style>body{font:18px/1.5 system-ui;margin:20vh auto 0;max-width:28em;padding:0 1.5em;color:#123d3b}</style>\
  <h1>Облако временно недоступно</h1>\
  <p>Файлы сейчас нельзя открыть или загрузить. Попробуйте позже.</p></html>
  """

  def serve(socket, address, patience) do
    with {:ok, first} <- :ssl.recv(socket, 0, @silence) do
      case Links.open(address, first, patience) do
        {:ok, link, rest} ->
          with :ok <- :ssl.send(socket, rest), do: join(socket, link)

        :error ->
          :ssl.send(socket, unavailable())
          # An upload may still be coming. Without a pause its sender sees no page.
          :ssl.shutdown(socket, :write)
          :ssl.recv(socket, 0, 1_000)
          :ssl.close(socket)
      end
    end
  end

  # Each direction reads only after its last block was taken by the other side.
  defp join(browser, link) do
    {pid, ref} = spawn_monitor(fn -> pass(browser, link) end)
    pass(link, browser)
    receive do: ({:DOWN, ^ref, _, ^pid, _} -> :ok)
  end

  # What was read is already sent when the end of the other side is seen.
  defp pass(from, to) do
    with {:ok, data} <- :ssl.recv(from, 0),
         :ok <- :ssl.send(to, data) do
      pass(from, to)
    else
      _ ->
        :ssl.close(to)
        :ssl.close(from)
    end
  end

  defp unavailable do
    [
      "HTTP/1.1 503 Service Unavailable\r\ncontent-type: text/html; charset=utf-8\r\n",
      "content-length: #{byte_size(@page)}\r\ncache-control: no-store\r\nretry-after: 30\r\n",
      "content-security-policy: default-src 'none'; style-src 'unsafe-inline'\r\n",
      "x-content-type-options: nosniff\r\nconnection: close\r\n\r\n",
      @page
    ]
  end
end

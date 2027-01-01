defmodule PerimetrCloud.External.Router do
  @moduledoc """
  All that can be reached from outside: the pages of `Site` under one name and the
  editor under the other. The site of the office is not behind this at all, so
  whoever holds the server in the internet cannot reach it either.
  """
  @behaviour Plug
  import Plug.Conn
  alias PerimetrCloud.External.Site
  alias PerimetrCloud.Office.Gateway

  @impl true
  def init(config) do
    origin = "https://" <> config.site

    {module, given} =
      config.pages ||
        {Site, %{origin: origin, docs: "https://" <> config.docs}}

    %{
      site: config.site,
      docs: config.docs,
      pages: {module, module.init(given)},
      gateway: Gateway.init(%{authority: config.docs, home: origin, back: origin <> "/"})
    }
  end

  @impl true
  def call(conn, opts) do
    case get_req_header(conn, "host") do
      [host] when host == opts.site ->
        {module, given} = opts.pages
        module.call(conn, given)

      [host] when host == opts.docs ->
        Gateway.external(conn, opts.gateway)

      _ ->
        conn |> put_resp_header("connection", "close") |> send_resp(404, "")
    end
  end
end

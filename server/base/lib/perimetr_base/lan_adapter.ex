defmodule PerimetrBase.LanAdapter do
  @moduledoc false
  alias PerimetrBase.RuntimeConfig
  import Plug.Conn

  # Run before Phoenix dispatches sockets as well as ordinary requests.
  def child_specs(endpoint, conf) do
    if conf[:qa_runtime].lan do
      secure_children(endpoint, conf)
    else
      Bandit.PhoenixAdapter.child_specs(endpoint, conf)
    end
  end

  defp secure_children(endpoint, conf) do
    opts =
      [plug: {__MODULE__, {endpoint, conf[:qa_runtime]}}, scheme: :https, otp_app: conf[:otp_app]] ++
        Keyword.fetch!(conf, :https)

    [Supervisor.child_spec(Bandit.child_spec(opts), id: {endpoint, :https})]
  end

  defdelegate server_info(endpoint, scheme), to: Bandit.PhoenixAdapter
  def init({endpoint, config}), do: {endpoint, endpoint.init([]), config}

  def call(c, {endpoint, options, config}) do
    origins = get_req_header(c, "origin")

    if RuntimeConfig.client?(config, c.remote_ip, c.scheme) and
         RuntimeConfig.valid_host?(config, c.host, c.port, get_req_header(c, "host")) and
         Enum.all?(
           ~w(forwarded x-forwarded-for x-forwarded-host x-forwarded-proto),
           &(get_req_header(c, &1) == [])
         ) and
         (origins == [RuntimeConfig.origin(config)] or
            (origins == [] and not match?(["live" | _], c.path_info))) do
      endpoint.call(c, options)
    else
      send_resp(c, 403, "")
    end
  end
end

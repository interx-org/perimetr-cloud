defmodule PerimetrBase.Endpoint do
  use Phoenix.Endpoint, otp_app: :perimetr_base

  @cookie [
    store: :cookie,
    key: "_perimetr_base_qa",
    signing_salt: "perimetr-base-v1",
    http_only: true,
    same_site: "Strict",
    path: "/"
  ]
  def session do
    case config(:qa_runtime) do
      %{lan: %{}, port: port} ->
        Keyword.merge(@cookie, key: "_perimetr_cloud_#{port}", secure: true)

      %{system_id: nil} ->
        @cookie

      %{port: port} ->
        Keyword.put(@cookie, :key, "_perimetr_base_qa_#{port}")
    end
  end

  def boot(http, runtime) do
    opts = PerimetrBase.RuntimeConfig.endpoint(runtime)
    start_link(Keyword.merge(opts, server: http, secret_key_base: PerimetrBase.Gate.key()))
  end

  socket("/live", Phoenix.LiveView.Socket,
    websocket: [connect_info: [session: {__MODULE__, :session, []}], max_frame_size: 65536],
    longpoll: false
  )

  plug(PerimetrBase.Router)
end

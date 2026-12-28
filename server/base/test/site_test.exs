defmodule PerimetrBase.SiteTest do
  # The running site: its TLS and its journal.
  use ExUnit.Case, async: false
  alias PerimetrBase.RuntimeConfig

  defmodule Hello do
    def init(opts), do: opts
    def call(conn, _), do: Plug.Conn.send_resp(conn, 200, "")
  end

  @tag :tmp_dir
  test "TLS 1.3 and 1.2 with forward secrecy, nothing older or weaker", %{tmp_dir: dir} do
    File.chmod!(dir, 0o700)
    PerimetrCloud.TLS.create!(dir, "192.168.10.4")

    conf =
      RuntimeConfig.load!(
        &Map.get(
          %{
            "BASE_HTTP_PORT" => "49163",
            "CLOUD_LAN" => "192.168.10.4",
            "CLOUD_CLIENTS" => "192.168.10.0/24",
            "CLOUD_CERT" => Path.join(dir, "server.crt"),
            "CLOUD_KEY" => Path.join(dir, "server.key"),
            "BASE_MANAGED_QA" => "1",
            "BASE_DRIVE_QA" => "1",
            "BASE_PG_SYSTEM_ID" => "1",
            "BASE_BUILD_SHA" => String.duplicate("0", 40)
          },
          &1
        )
      )

    # The real options of the site, only on this computer.
    https = RuntimeConfig.endpoint(conf)[:https]
    site = [plug: Hello, scheme: :https, startup_log: false]
    site = Keyword.merge(site ++ https, ip: {127, 0, 0, 1}, port: 0)
    {:ok, {_, port}} = {Bandit, site} |> start_supervised!() |> ThousandIsland.listener_info()

    connect = fn opts ->
      opts = [verify: :verify_none, log_level: :none, active: false] ++ opts

      with {:ok, socket} <- :ssl.connect({127, 0, 0, 1}, port, opts, 5000) do
        {:ok, info} = :ssl.connection_information(socket, [:protocol, :selected_cipher_suite])
        :ssl.close(socket)
        {info[:protocol], info[:selected_cipher_suite].key_exchange}
      end
    end

    assert {:"tlsv1.3", _} = connect.([])
    assert {:"tlsv1.2", :ecdhe_rsa} = connect.(versions: [:"tlsv1.2"])
    assert {:error, _} = connect.(versions: [:"tlsv1.1"])

    for weak <- [~c"AES256-GCM-SHA384", ~c"ECDHE-RSA-AES256-SHA384"],
        do: assert({:error, _} = connect.(versions: [:"tlsv1.2"], ciphers: [weak]))
  end

  test "the journal of the service has our notices, but not those of the libraries" do
    ours = [PerimetrCloud.Office.Engine, PerimetrBase.DriveDocs, PerimetrBase.DriveSpace]
    on_exit(fn -> for m <- ours, do: Logger.delete_module_level(m) end)
    on_exit(fn -> Logger.delete_application_level(:perimetr_base) end)
    assert :ok = PerimetrBase.Application.journal()

    for module <- ours do
      assert :logger.allow(:notice, module)
      refute :logger.allow(:info, module)
    end

    for module <- [Bandit, Phoenix.Logger, Postgrex.Protocol],
        do: refute(:logger.allow(:notice, module))
  end
end

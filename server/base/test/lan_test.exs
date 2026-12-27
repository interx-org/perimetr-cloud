defmodule PerimetrBase.LanTest do
  use ExUnit.Case, async: true
  alias PerimetrBase.RuntimeConfig, as: R

  @cfg %{
    "BASE_MANAGED_QA" => "1",
    "BASE_HTTP_PORT" => "49163",
    "BASE_DRIVE_QA" => "1",
    "BASE_BUILD_SHA" => String.duplicate("a", 40),
    "BASE_PG_SYSTEM_ID" => "123456",
    "CLOUD_LAN" => "192.168.10.4",
    "CLOUD_CLIENTS" => "192.168.10.0/24,10.8.0.5/32",
    "CLOUD_CERT" => "server.crt",
    "CLOUD_KEY" => "server.key"
  }
  defp config(map), do: R.load!(&Map.get(map, &1))

  @label "p-0123456789abcdef01234567"
  @dns @label <> ".cloud.example"
  @named Map.put(@cfg, "CLOUD_DNS_NAME", @dns)

  test "named HTTPS binds only to the LAN address and accepts one explicit authority" do
    conf = config(@named)
    opts = R.endpoint(conf)
    refute opts[:http]
    assert opts[:https][:ip] == {192, 168, 10, 4}
    assert opts[:https][:port] == 49163
    assert opts[:url] == [scheme: "https", host: @dns, port: 49163]
    assert R.origin(conf) == "https://#{@dns}:49163"
    assert opts[:check_origin] == [R.origin(conf)]
    assert R.valid_host?(conf, @dns, 49163, ["#{@dns}:49163"])
    refute R.valid_host?(conf, @dns, 49164, ["#{@dns}:49164"])

    for host <- [
          @cfg["CLOUD_LAN"],
          "localhost",
          @dns <> ".",
          String.upcase(@dns),
          @dns <> ".evil"
        ] do
      refute R.valid_host?(conf, host, 49163, ["#{host}:49163"])
      refute R.valid_host?(conf, @dns, 49163, ["#{host}:49163"])
    end

    for headers <- [[], [@dns], ["#{@dns}:49164"], List.duplicate("#{@dns}:49163", 2)] do
      refute R.valid_host?(conf, @dns, 49163, headers)
    end
  end

  test "only configured CIDRs may connect in named mode, even from the bind address" do
    conf = config(%{@named | "CLOUD_CLIENTS" => "10.8.0.5/32"})
    assert R.client?(conf, {10, 8, 0, 5}, :https)
    refute R.client?(conf, {10, 8, 0, 5}, :http)
    refute R.client?(conf, {10, 8, 0, 6}, :https)
    refute R.client?(conf, conf.lan.ip, :https)
    assert R.client?(config(%{@cfg | "CLOUD_CLIENTS" => "10.8.0.5/32"}), conf.lan.ip, :https)
  end

  test "a DNS name requires every managed LAN setting" do
    assert_raise ArgumentError, fn -> config(%{"CLOUD_DNS_NAME" => @dns}) end

    for key <- Map.keys(@cfg) do
      assert_raise ArgumentError, fn -> config(Map.delete(@named, key)) end
    end
  end

  test "DNS names must be canonical, bounded and in a multi-label zone" do
    label = String.duplicate("a", 63)
    longest = "#{@label}.#{label}.#{label}.#{String.duplicate("b", 45)}"
    assert byte_size(longest) == 200

    for name <- [longest, "#{@label}.1.ab", "#{@label}.a-0.b--2.#{label}"] do
      assert config(Map.put(@cfg, "CLOUD_DNS_NAME", name)).lan.host == name
    end

    bad_zones =
      ~w(example a.b a.b2 a.Ab A.bc é.bc a..bc -a.bc a-.bc a_b.bc #{label}b.bc a.#{label}b)

    for zone <- bad_zones do
      assert_raise ArgumentError, fn ->
        config(Map.put(@cfg, "CLOUD_DNS_NAME", "#{@label}.#{zone}"))
      end
    end

    for name <- [
          "",
          "192.168.10.4",
          " #{@dns}",
          @dns <> "\n",
          @dns <> ":49163",
          @dns <> ".",
          longest <> "a",
          String.replace_prefix(@dns, "p-", "q-"),
          String.replace(@dns, "f", "F"),
          String.replace(@dns, "f", "g"),
          String.replace(@dns, "f", ""),
          String.replace(@dns, "f", "ff")
        ] do
      assert_raise ArgumentError, fn -> config(Map.put(@cfg, "CLOUD_DNS_NAME", name)) end
    end
  end

  test "private-only HTTPS and strict origin" do
    conf = config(@cfg)
    opts = R.endpoint(conf)
    refute opts[:http]
    assert opts[:https][:http_2_options][:enabled] == false
    assert opts[:https][:ip] == {192, 168, 10, 4}
    assert opts[:check_origin] == ["https://192.168.10.4:49163"]
    assert R.valid_host?(conf, "192.168.10.4", 49163, ["192.168.10.4:49163"])
    refute R.valid_host?(conf, "localhost", 49163, ["localhost:49163"])
    assert R.client?(conf, {192, 168, 10, 9}, :https)
    assert R.client?(conf, {10, 8, 0, 5}, :https)
    refute R.client?(conf, {10, 8, 0, 6}, :https)
    refute R.client?(conf, {192, 168, 10, 9}, :http)
    refute R.client?(conf, {127, 0, 0, 1}, :https)
  end

  test "never broaden access on a partial or unsafe LAN configuration" do
    for k <- ~w(CLOUD_CERT CLOUD_KEY CLOUD_CLIENTS CLOUD_LAN BASE_MANAGED_QA BASE_DRIVE_QA) do
      assert_raise ArgumentError, fn -> config(Map.delete(@cfg, k)) end
    end

    for ip <- ~w(0.0.0.0 8.8.8.8 ::1 127.0.0.1 192.168.010.4) do
      assert_raise ArgumentError, fn -> config(Map.put(@cfg, "CLOUD_LAN", ip)) end
    end

    for cidr <- ["", "0.0.0.0/0", "10.0.0.0/7", "192.168.10.0/24,8.8.8.8/32", "192.168.10.0/15"] do
      assert_raise ArgumentError, fn -> config(Map.put(@cfg, "CLOUD_CLIENTS", cidr)) end
    end
  end
end

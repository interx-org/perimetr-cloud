defmodule PerimetrCloud.TLSTest do
  use ExUnit.Case, async: true
  alias PerimetrCloud.TLS

  @moduletag :tmp_dir
  @host "192.168.50.4"

  setup %{tmp_dir: dir} do
    File.chmod!(dir, 0o700)
    %{dir: dir}
  end

  # Windows has no such rights: there `Files` closes the folder.
  @tag :unix
  test "a new certificate is valid for the address and short enough for Apple", %{dir: dir} do
    assert TLS.create!(dir, @host) == :ok
    assert Enum.sort(File.ls!(dir)) == ~w(ca.crt ca.key server.crt server.key)

    for name <- File.ls!(dir),
        do: assert(Bitwise.band(File.stat!(Path.join(dir, name)).mode, 0o777) == 0o600)

    assert verified?(dir, @host)
    refute verified?(dir, "192.168.50.5")
    assert lasts?(dir, "ca.crt", 3600) and lasts?(dir, "server.crt", 790)
    refute lasts?(dir, "server.crt", 825)

    text = text(dir, "server.crt")
    assert text =~ "CA:FALSE"
    assert text =~ "TLS Web Server Authentication"
    assert text =~ "Digital Signature, Key Encipherment"
    assert text(dir, "ca.crt") =~ "CA:TRUE, pathlen:0"
    assert text(dir, "ca.crt") =~ "Subject: CN=Perimetr Cloud CA #{@host}"

    assert TLS.renew!(dir, @host) == false
  end

  test "algorithm parameters are written as browsers require", %{dir: dir} do
    # RFC 4055: NULL, not absent. OpenSSL accepts both, BoringSSL does not.
    TLS.create!(dir, @host)

    for name <- ~w(ca.crt server.crt) do
      {text, 0} = openssl(dir, ~w(asn1parse -in #{name}))
      lines = String.split(text, "\n")

      after_rsa =
        for {line, next} <- Enum.zip(lines, tl(lines)),
            line =~ ~r/RSAEncryption|rsaEncryption/,
            do: next

      assert length(after_rsa) == 3
      assert Enum.all?(after_rsa, &(&1 =~ "NULL"))
    end
  end

  test "a browser-like client accepts it and refuses a foreign CA", %{dir: dir} do
    TLS.create!(dir, "127.0.0.1")
    other = Path.join(dir, "other")
    File.mkdir!(other)
    TLS.create!(other, "127.0.0.1")
    {:ok, port} = serve(dir)
    assert {:ok, _} = connect(port, Path.join(dir, "ca.crt"))
    assert {:error, _} = connect(port, Path.join(other, "ca.crt"))
  end

  test "an expiring certificate is replaced under the same CA", %{dir: dir} do
    TLS.create!(dir, @host, days: 30)
    before = pair(dir)
    assert TLS.renew!(dir, @host)
    later = pair(dir)
    assert hd(before) == hd(later)
    assert tl(before) != tl(later)
    assert verified?(dir, @host) and lasts?(dir, "server.crt", 790)
  end

  test "a renewal cut between the two files heals on the next start", %{dir: dir} do
    TLS.create!(dir, @host)
    old = File.read!(Path.join(dir, "server.crt"))
    TLS.renew!(dir, @host, force: true)
    File.write!(Path.join(dir, "server.crt"), old)
    assert TLS.renew!(dir, @host)
    assert verified?(dir, @host)
    assert TLS.renew!(dir, @host) == false
  end

  test "a new address is signed by the same CA", %{dir: dir} do
    TLS.create!(dir, "192.168.50.9")
    ca = File.read!(Path.join(dir, "ca.crt"))
    refute verified?(dir, @host)
    assert TLS.renew!(dir, @host)
    assert verified?(dir, @host)
    assert File.read!(Path.join(dir, "ca.crt")) == ca
  end

  test "a CA made by the previous generation keeps working", %{dir: dir} do
    # The same settings as cloud.py gave to openssl.
    File.write!(Path.join(dir, "tls.cnf"), """
    [req]
    prompt = no
    distinguished_name = dn
    [dn]
    CN = Perimetr Cloud CA #{@host}
    [root]
    basicConstraints = critical,CA:TRUE,pathlen:0
    keyUsage = critical,keyCertSign,cRLSign
    subjectKeyIdentifier = hash
    authorityKeyIdentifier = keyid:always
    """)

    openssl(dir, ~w(req -x509 -newkey rsa:3072 -nodes -sha256 -days 3650 -extensions root
      -config tls.cnf -keyout ca.key -out ca.crt))

    File.write!(Path.join(dir, "server.crt"), "")
    File.write!(Path.join(dir, "server.key"), "")
    ca = File.read!(Path.join(dir, "ca.crt"))
    assert TLS.renew!(dir, @host)
    assert verified?(dir, @host)
    assert File.read!(Path.join(dir, "ca.crt")) == ca
  end

  defp pair(dir),
    do: for(x <- ~w(ca.crt server.crt server.key), do: File.read!(Path.join(dir, x)))

  defp openssl(dir, args), do: System.cmd("openssl", args, cd: dir, stderr_to_stdout: true)

  defp verified?(dir, host) do
    {_, code} = openssl(dir, ~w(verify -x509_strict -CAfile ca.crt server.crt))
    [{_, der, _}] = dir |> Path.join("server.crt") |> File.read!() |> :public_key.pem_decode()
    {:ok, address} = :inet.parse_ipv4strict_address(to_charlist(host))

    # The openssl of macOS cannot check an address.
    code == 0 and :public_key.pkix_verify_hostname(der, ip: address) and
      key(dir, ~w(x509 -in server.crt -pubkey)) == key(dir, ~w(pkey -in server.key -pubout))
  end

  defp key(dir, args) do
    {out, 0} = openssl(dir, args ++ if(hd(args) == "x509", do: ["-noout"], else: []))
    out
  end

  defp lasts?(dir, name, days),
    do: elem(openssl(dir, ~w(x509 -in #{name} -noout -checkend #{days * 86400})), 1) == 0

  defp text(dir, name), do: elem(openssl(dir, ~w(x509 -in #{name} -noout -text)), 0)

  defp serve(dir) do
    {:ok, listener} =
      :ssl.listen(0,
        ip: {127, 0, 0, 1},
        certfile: Path.join(dir, "server.crt"),
        keyfile: Path.join(dir, "server.key"),
        log_level: :none
      )

    spawn_link(fn ->
      for _ <- 1..2 do
        {:ok, socket} = :ssl.transport_accept(listener)
        :ssl.handshake(socket, 5000)
      end

      Process.sleep(:infinity)
    end)

    {:ok, {_, port}} = :ssl.sockname(listener)
    {:ok, port}
  end

  defp connect(port, ca),
    do:
      :ssl.connect(
        {127, 0, 0, 1},
        port,
        [cacertfile: ca, verify: :verify_peer, log_level: :none],
        5000
      )
end

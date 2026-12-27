defmodule PerimetrBase.DriveDocsTest do
  use ExUnit.Case, async: false
  alias PerimetrBase.{DataFiles, DriveDocs}

  @key String.duplicate("aF01", 16)
  @origin "https://10.20.30.40:8443"
  @env %{"CLOUD_DOCS_KEY" => @key, "CLOUD_DOCS_ORIGIN" => @origin}

  defp config(key, origin) do
    DriveDocs.config!(&%{"CLOUD_DOCS_KEY" => key, "CLOUD_DOCS_ORIGIN" => origin}[&1])
  end

  test "both settings or neither, one private HTTPS origin and no secret in errors" do
    assert config(nil, nil) == nil
    assert config(@key, @origin) == %{key: @key, origin: @origin}

    for {key, origin} <- [
          {@key, nil},
          {nil, @origin},
          {"", ""},
          {@key <> "\n", @origin},
          {String.duplicate("g", 64), @origin},
          {@key, "http://10.20.30.40:8443"},
          {@key, "https://10.20.30.40"},
          {@key, "https://10.20.30.40:65536"},
          {@key, "https://10.20.30.40:8443/"},
          {@key, "https://10.20.30.40:8443; script-src *"},
          {@key, "https://010.20.30.40:8443"},
          {@key, "https://8.8.8.8:8443"},
          {@key, "https://docs.example.org:8443"}
        ] do
      error = assert_raise ArgumentError, fn -> config(key, origin) end
      refute error.message =~ @key
    end
  end

  test "Office formats are editable, PDF is only viewed" do
    for name <- ~w(a.docx a.XLSX a.pptx), do: assert(DriveDocs.mode(name) == :edit)
    assert DriveDocs.mode("a.PDF") == :view
    for name <- ~w(a.doc a.docm a.pdf.exe a docx), do: assert(DriveDocs.mode(name) == nil)
  end

  @tag :tmp_dir
  test "the port file is replaced on start, private and never written through a link", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "docs.port")
    File.write!(path, "1\n")
    File.write!(path <> ".tmp", "interrupted")
    DataFiles.publish_port!(dir, 4321)
    assert File.read!(path) == "4321\n"
    refute File.exists?(path <> ".tmp")

    if match?({:unix, _}, :os.type()) do
      assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
      File.rm!(path)
      target = Path.join(dir, "target")
      File.write!(target, "keep")
      File.ln_s!(target, path)
      assert_raise RuntimeError, fn -> DataFiles.publish_port!(dir, 4321) end
      assert File.read!(target) == "keep"
    end
  end

  describe "listener" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      previous = Map.new(@env, fn {name, _} -> {name, System.get_env(name)} end)
      System.put_env(@env)
      on_exit(fn -> System.put_env(previous) end)
      assert DriveDocs.origin() == nil
      start_supervised!({DriveDocs, dir})
      %{port: read_port(dir)}
    end

    test "answers one framed request per socket without revealing why access failed", ctx do
      assert DriveDocs.origin() == @origin
      cap = String.duplicate("x", 43)
      denied = %{"ok" => false, "error" => "forbidden"}

      for request <- [
            %{op: "check", cap: cap},
            %{key: String.upcase(@key), op: "check", cap: cap},
            %{key: [@key], op: "check", cap: cap},
            %{key: @key, op: "open", cap: cap},
            %{key: @key, op: "check", cap: cap},
            %{key: @key, op: "info", cap: cap},
            %{key: @key, op: "read", cap: cap, offset: 0},
            %{key: @key, op: "begin", cap: cap, expected: 1, total: 4},
            %{key: @key, op: "chunk", cap: cap, upload: "u", offset: 0, data: "UEsDBA=="},
            %{key: @key, op: "finish", cap: cap, upload: "u", expected: 1, total: 4},
            %{key: @key, op: "recovery_begin", cap: cap, expected: 1, total: 4},
            %{
              key: @key,
              op: "recovery_chunk",
              cap: cap,
              upload: "u",
              offset: 0,
              data: "UEsDBA=="
            },
            %{key: @key, op: "recovery_finish", cap: cap, upload: "u", expected: 1, total: 4}
          ],
          do: assert(call(ctx.port, Jason.encode!(request)) == denied)

      for packet <- ["", "not json", "[]", <<255>>],
          do: assert(call(ctx.port, packet) == denied)

      save = %{key: @key, op: "save", cap: cap, expected: 1}

      for {request, error} <- [
            {%{key: @key, op: "other", cap: cap}, "invalid_input"},
            {%{key: @key, op: "check", cap: 1}, "invalid_input"},
            {save, "invalid_input"},
            {Map.put(save, :data, "UEsDBA"), "invalid_input"},
            {Map.put(save, :data, Base.encode64("plain")), "unsupported"},
            {Map.put(save, :data, Base.encode64(:binary.copy("x", 1_048_577))), "too_large"},
            {Map.put(save, :data, Base.encode64(<<"PK", 3, 4>>)), "forbidden"}
          ] do
        assert call(ctx.port, Jason.encode!(request)) == %{"ok" => false, "error" => error}
      end

      socket = connect(ctx.port)
      :ok = :gen_tcp.send(socket, "{}")
      assert {:ok, _} = :gen_tcp.recv(socket, 0, 5000)
      assert {:error, :closed} = :gen_tcp.recv(socket, 0, 5000)
    end

    test "block operations validate their fields before any lookup", ctx do
      base = %{key: @key, cap: String.duplicate("x", 43)}
      chunk = Map.merge(base, %{op: "chunk", upload: "u", offset: 0})
      start = Map.merge(base, %{op: "begin", expected: 1, total: 4})
      finish = Map.merge(base, %{op: "finish", upload: "u", expected: 1, total: 4})
      block = :binary.copy("x", 1_048_576)

      for {request, error} <- [
            {Map.put(base, :op, "read"), "invalid_input"},
            {Map.merge(base, %{op: "read", offset: -1}), "invalid_input"},
            {Map.merge(base, %{op: "read", offset: "0"}), "invalid_input"},
            {%{start | total: 0}, "invalid_input"},
            {%{start | total: 4.0}, "invalid_input"},
            {%{start | expected: nil}, "invalid_input"},
            {chunk, "invalid_input"},
            {Map.put(chunk, :data, "?"), "invalid_input"},
            {Map.put(chunk, :data, ""), "invalid_input"},
            {Map.put(chunk, :data, Base.encode64("plain")), "unsupported"},
            {Map.put(chunk, :data, Base.encode64(block <> "x")), "too_large"},
            # A full block fits in one frame. Only the first carries a signature.
            {Map.merge(chunk, %{offset: 1_048_576, data: Base.encode64(block)}), "forbidden"},
            {%{finish | upload: 1}, "invalid_input"},
            {%{finish | total: "4"}, "invalid_input"}
          ] do
        assert call(ctx.port, Jason.encode!(request)) == %{"ok" => false, "error" => error}
      end
    end

    test "recovery operations need the key and validate fields before any lookup", ctx do
      base = %{key: @key, cap: String.duplicate("x", 43)}
      chunk = Map.merge(base, %{op: "recovery_chunk", upload: "u", offset: 0})
      start = Map.merge(base, %{op: "recovery_begin", expected: 1, total: 4})
      finish = Map.merge(base, %{op: "recovery_finish", upload: "u", expected: 1, total: 4})
      block = :binary.copy("x", 1_048_576)

      for {request, error} <- [
            {Map.delete(start, :key), "forbidden"},
            {Map.delete(finish, :key), "forbidden"},
            {%{start | total: 0}, "invalid_input"},
            {%{start | expected: "1"}, "invalid_input"},
            {chunk, "invalid_input"},
            {Map.put(chunk, :data, ""), "invalid_input"},
            {Map.put(chunk, :data, Base.encode64("plain")), "unsupported"},
            {Map.put(chunk, :data, Base.encode64(block <> "x")), "too_large"},
            {Map.merge(chunk, %{offset: 1_048_576, data: Base.encode64(block)}), "forbidden"},
            {%{finish | upload: 1}, "invalid_input"},
            {%{finish | total: "4"}, "invalid_input"},
            {%{finish | op: "recovery_abandon"}, "invalid_input"}
          ] do
        assert call(ctx.port, Jason.encode!(request)) == %{"ok" => false, "error" => error}
      end
    end

    test "release reclaims only its capability and keeps the bound on live opens", ctx do
      issue = fn -> GenServer.call(DriveDocs, {:issue, %{user: 1}}) end
      live = for _ <- 1..50, do: elem(issue.(), 1)
      assert {:error, :busy} = issue.()
      req = %{key: @key, cap: hd(live), op: "release"}
      assert %{"ok" => false} = call(ctx.port, Jason.encode!(Map.delete(req, :key)))
      assert {:error, :busy} = issue.()
      for _ <- 1..2, do: assert(call(ctx.port, Jason.encode!(req)) == %{"ok" => true})
      assert map_size(:sys.get_state(DriveDocs).caps) == 49

      for _ <- 1..55 do
        {:ok, cap} = issue.()
        assert call(ctx.port, Jason.encode!(%{req | cap: cap})) == %{"ok" => true}
      end

      assert map_size(:sys.get_state(DriveDocs).caps) == 49
    end

    test "the sweep drops only expired capabilities" do
      now = System.monotonic_time(:second)
      caps = %{"old" => %{expires: now}, "live" => %{expires: now + 100}}
      :sys.replace_state(DriveDocs, &%{&1 | caps: caps})
      send(DriveDocs, :sweep)
      assert Map.keys(:sys.get_state(DriveDocs).caps) == ["live"]
    end

    test "an oversized frame or a dropped client leaves the service running", ctx do
      {:ok, raw} = :gen_tcp.connect({127, 0, 0, 1}, ctx.port, [:binary, active: false])
      :ok = :gen_tcp.send(raw, <<2_000_001::32>>)
      :gen_tcp.recv(raw, 0, 5000)
      :gen_tcp.close(raw)
      for _ <- 1..10, do: :gen_tcp.close(connect(ctx.port))
      assert %{"ok" => false} = call(ctx.port, "{}")
    end

    test "a restart publishes the new port and a stop removes it", ctx do
      server = Process.whereis(DriveDocs)
      refute inspect(:sys.get_status(server), limit: :infinity) =~ @key
      stop_supervised!(DriveDocs)
      refute File.exists?(Path.join(ctx.tmp_dir, "docs.port"))
      assert DriveDocs.origin() == nil
      assert {:error, _} = :gen_tcp.connect({127, 0, 0, 1}, ctx.port, [], 1000)
      start_supervised!({DriveDocs, ctx.tmp_dir})
      assert %{"ok" => false} = call(read_port(ctx.tmp_dir), "{}")
    end
  end

  defp read_port(dir),
    do: Path.join(dir, "docs.port") |> File.read!() |> String.trim() |> String.to_integer()

  defp connect(port) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, packet: 4, active: false])
    socket
  end

  defp call(port, packet) do
    socket = connect(port)
    :ok = :gen_tcp.send(socket, packet)
    {:ok, reply} = :gen_tcp.recv(socket, 0, 5000)
    :gen_tcp.close(socket)
    Jason.decode!(reply)
  end
end

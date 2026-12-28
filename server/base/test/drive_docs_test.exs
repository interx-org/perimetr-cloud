defmodule PerimetrBase.DriveDocsTest do
  use ExUnit.Case, async: false
  alias PerimetrBase.DriveDocs

  @origin "https://10.20.30.40:8443"
  @cap String.duplicate("x", 43)
  @block :binary.copy("x", 1_048_576)

  defp config(origin), do: DriveDocs.config!(&%{"CLOUD_DOCS_ORIGIN" => origin}[&1])

  test "no setting or one private HTTPS origin" do
    assert config(nil) == nil
    assert config(@origin) == %{origin: @origin}

    for origin <- [
          "",
          "http://10.20.30.40:8443",
          "https://10.20.30.40",
          "https://10.20.30.40:65536",
          "https://10.20.30.40:8443/",
          "https://10.20.30.40:8443; script-src *",
          "https://010.20.30.40:8443",
          "https://8.8.8.8:8443",
          "https://docs.example.org:8443"
        ],
        do: assert_raise(ArgumentError, fn -> config(origin) end)
  end

  test "Office formats and PDF are editable" do
    for name <- ~w(a.docx a.XLSX a.pptx a.PDF), do: assert(DriveDocs.mode(name) == :edit)
    for name <- ~w(a.doc a.XLS a.ppt), do: assert(DriveDocs.mode(name) == :view)
    for name <- ~w(a.dot a.docm a.pdf.exe a docx), do: assert(DriveDocs.mode(name) == nil)
  end

  test "without the service there is no origin and every call is unavailable" do
    assert DriveDocs.origin() == nil
    assert DriveDocs.call(:check, @cap) == {:error, :unavailable}
  end

  describe "service" do
    setup do
      previous = System.get_env("CLOUD_DOCS_ORIGIN")
      System.put_env("CLOUD_DOCS_ORIGIN", @origin)

      on_exit(fn ->
        if previous,
          do: System.put_env("CLOUD_DOCS_ORIGIN", previous),
          else: System.delete_env("CLOUD_DOCS_ORIGIN")
      end)

      start_supervised!({DriveDocs, []})
      :ok
    end

    test "opens no port and does not say why access failed" do
      assert DriveDocs.origin() == @origin
      ports = for port <- Port.list(), {:connected, pid} <- [Port.info(port, :connected)], do: pid
      refute Process.whereis(DriveDocs) in ports

      for {op, fields} <- [
            open: %{},
            check: %{},
            info: %{},
            opened: %{},
            read: %{offset: 0},
            begin: %{expected: 1, total: 4},
            chunk: %{upload: "u", offset: 0, data: <<"PK", 3, 4>>},
            finish: %{upload: "u", expected: 1, total: 4},
            save: %{expected: 1, data: <<"PK", 3, 4>>},
            recovery_begin: %{expected: 1, total: 4},
            recovery_chunk: %{upload: "u", offset: 0, data: <<"PK", 3, 4>>},
            recovery_finish: %{upload: "u", expected: 1, total: 4}
          ],
          do: assert({op, DriveDocs.call(op, @cap, fields)} == {op, {:error, :forbidden}})
    end

    test "fields are validated before any lookup" do
      chunk = %{upload: "u", offset: 0}
      start = %{expected: 1, total: 4}
      finish = %{upload: "u", expected: 1, total: 4}

      for {op, fields, error} <- [
            {:other, %{}, :invalid_input},
            {:save, %{expected: 1}, :invalid_input},
            {:save, %{expected: 1, data: "plain"}, :unsupported},
            {:save, %{expected: 1, data: @block <> "x"}, :too_large},
            {:read, %{}, :invalid_input},
            {:read, %{offset: -1}, :invalid_input},
            {:read, %{offset: "0"}, :invalid_input},
            {:begin, %{start | total: 0}, :invalid_input},
            {:begin, %{start | total: 4.0}, :invalid_input},
            {:begin, %{start | expected: nil}, :invalid_input},
            {:finish, %{finish | upload: 1}, :invalid_input},
            {:finish, %{finish | total: "4"}, :invalid_input},
            {:recovery_begin, %{start | total: 0}, :invalid_input},
            {:recovery_begin, %{start | expected: "1"}, :invalid_input},
            {:recovery_begin, Map.put(start, :original_upload, "u"), :invalid_input},
            {:recovery_finish, %{finish | upload: 1}, :invalid_input},
            {:recovery_finish, %{finish | total: "4"}, :invalid_input},
            {:recovery_abandon, finish, :invalid_input},
            # Only finish and recovery name a second author.
            {:check, %{peer: @cap}, :invalid_input},
            {:finish, Map.put(finish, :peer, "short"), :invalid_input}
          ],
          do: assert({op, DriveDocs.call(op, @cap, fields)} == {op, {:error, error}})

      for op <- [:chunk, :recovery_chunk] do
        assert DriveDocs.call(op, @cap, chunk) == {:error, :invalid_input}

        for {data, offset, error} <- [
              {"", 0, :invalid_input},
              {"plain", 0, :unsupported},
              {@block <> "x", 0, :too_large},
              # Only the first block carries a signature.
              {@block, 1_048_576, :forbidden}
            ],
            do:
              assert(
                DriveDocs.call(op, @cap, %{upload: "u", offset: offset, data: data}) ==
                  {:error, error}
              )
      end

      assert DriveDocs.call(:check, 1) == {:error, :invalid_input}
    end

    test "release reclaims only its capability and keeps the bound on live opens" do
      issue = fn -> GenServer.call(DriveDocs, {:issue, %{user: 1}}) end
      live = for _ <- 1..50, do: elem(issue.(), 1)
      assert {:error, :busy} = issue.()
      for _ <- 1..2, do: assert(DriveDocs.call(:release, hd(live)) == {:ok, %{}})
      assert map_size(:sys.get_state(DriveDocs).caps) == 49

      for _ <- 1..55 do
        {:ok, cap} = issue.()
        assert DriveDocs.call(:release, cap) == {:ok, %{}}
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

    test "capabilities stay out of status reports" do
      {:ok, cap} = GenServer.call(DriveDocs, {:issue, %{user: 1, session: "web:secret"}})
      report = inspect(:sys.get_status(Process.whereis(DriveDocs)), limit: :infinity)
      refute report =~ cap
      refute report =~ "web:secret"
    end
  end
end

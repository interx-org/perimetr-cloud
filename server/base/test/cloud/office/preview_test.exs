Code.require_file("../office_fixtures.exs", __DIR__)
Code.require_file("../office_programs.exs", __DIR__)

defmodule PerimetrCloud.Office.PreviewTest do
  use ExUnit.Case, async: false
  alias PerimetrCloud.Office.{Engine, Preview, Serial}
  import PerimetrCloud.OfficeFixtures
  @moduletag :capture_log

  @png <<137, "PNG\r\n", 26, 10, "picture">>
  defp types, do: {"[Content_Types].xml", "<Types/>"}
  defp word, do: {"word/document.xml", "<w/>"}

  test "only plain Word, Excel and PDF files go to the engine" do
    assert Preview.valid?("docx", docx("x"))
    assert Preview.valid?("xlsx", package("xl/workbook.xml", "<x/>"))
    assert Preview.valid?("pdf", "%PDF-1.7")

    for {kind, data} <- [
          {"docx", ""},
          {"docx", "%PDF-1.7"},
          {"pdf", docx("x")},
          {"xlsx", docx("x")},
          {"docx", zip([word()])},
          {"docx", docx("x", flags: 1)},
          {"docx", zip([types(), word(), {"a\\b", ""}])},
          {"docx", zip([types(), word(), {"../b", ""}])},
          {"docx", zip([types(), word(), {"word/vbaProject.bin", ""}])},
          {"docx", docx("x", size: 97 * 1_048_576)},
          {"pdf", "%PDF-" <> :binary.copy("x", 12 * 1_048_576)}
        ],
        do: refute(Preview.valid?(kind, data))
  end

  test "pages come in their order, anything unexpected is refused" do
    pages = for n <- 1..12, do: {"image#{n}.png", @png <> to_string(n)}
    assert Preview.pages(zip(Enum.shuffle(pages))) == {:ok, for({_, p} <- pages, do: p)}
    assert Preview.pages(@png) == {:ok, [@png]}

    for data <- [
          "",
          "<html>",
          zip([{"image2.png", @png}]),
          zip([{"image1.png", @png}, {"x", ""}]),
          zip(for(n <- 1..25, do: {"image#{n}.png", @png})),
          zip([{"image1.png", @png}], crc: 1),
          zip([{"image1.png", :binary.copy("x", 8 * 1_048_576 + 1)}])
        ],
        do: assert(Preview.pages(data) == :error)
  end

  defmodule Converter do
    import Plug.Conn
    def init(test), do: test

    def call(conn, test) do
      {:ok, body, conn} = read_body(conn)
      send(test, {:converter, conn.request_path, get_req_header(conn, "content-type"), body})

      send_resp(
        conn,
        200,
        PerimetrCloud.OfficeFixtures.zip([{"image1.png", <<137, "PNG\r\n", 26, 10>>}])
      )
    end
  end

  @tag :unix
  test "the engine draws a signed job and forgets exactly this one" do
    ctx = PerimetrCloud.OfficePrograms.setup()
    socket = Path.join(ctx.home, "e.sock")

    start_supervised!(
      {Bandit, plug: {Converter, self()}, ip: {:local, socket}, port: 0, startup_log: false}
    )

    start_supervised!({Serial, PerimetrCloud.Office.Previews})
    data = package("xl/workbook.xml", "<x/>")
    assert Preview.render("xlsx", data) == :error

    :ets.new(Engine, [:named_table])
    files = Path.join(ctx.home, "files")

    # Our job, the same content as a document that is open, another job, and links
    # that a broken engine could have left.
    for {name, content} <- [
          {"conv_1", data},
          {"conv_2", "other"},
          {"room", data},
          {"../state/conv_3", data}
        ] do
      File.mkdir_p!(Path.join(files, name))
      File.write!(Path.join([files, name, "origin.xlsx"]), content)
    end

    File.ln_s!(Path.join(ctx.home, "state/conv_3"), Path.join(files, "conv_4"))
    File.ln_s!(Path.join(ctx.home, "state"), Path.join(files, "conv_1/link"))

    :ets.insert(Engine,
      status: :ready,
      engine: %{socket: socket, key: "key", files: files, prefix: ""}
    )

    assert Preview.render("xlsx", data) == {:ok, [<<137, "PNG\r\n", 26, 10>>]}

    assert_received {:converter, "/converter/from-file",
                     ["multipart/form-data; boundary=" <> boundary], body}

    [_, token, file, "--\r\n"] = String.split(body, "--" <> boundary)
    [_, token] = String.split(token, "\r\n\r\n")
    [header, claims, mac] = token |> String.trim() |> String.split(".")
    signed = :crypto.mac(:hmac, :sha256, "key", header <> "." <> claims)
    assert Base.url_decode64!(mac, padding: false) == signed
    claims = claims |> Base.url_decode64!(padding: false) |> Jason.decode!()
    assert_in_delta claims["exp"], System.os_time(:second) + 50, 5

    assert %{
             "filetype" => "xlsx",
             "outputtype" => "png",
             "spreadsheetLayout" => %{"fitToWidth" => 1}
           } = claims

    assert String.ends_with?(file, data <> "\r\n")

    assert Enum.sort(File.ls!(files)) == ["conv_2", "conv_4", "room"]
    assert File.read!(Path.join(ctx.home, "state/conv_3/origin.xlsx")) == data
  end

  test "work runs one at a time and a failure ends only itself" do
    start_supervised!({Serial, __MODULE__.Line})
    line = __MODULE__.Line
    test = self()

    work = fn i ->
      send(test, {:in, i})
      Process.sleep(30)
      send(test, {:out, i})
    end

    tasks = for i <- 1..3, do: Task.async(fn -> Serial.run(line, fn -> work.(i) end) end)
    Task.await_many(tasks)

    assert [{:in, a}, {:out, a}, {:in, b}, {:out, b}, {:in, c}, {:out, c}] =
             for(_ <- 1..6, do: receive(do: (m -> m)))

    assert Enum.sort([a, b, c]) == [1, 2, 3]

    for bad <- [fn -> raise "x" end, fn -> exit(:x) end, fn -> throw(:x) end],
        do: assert(Serial.run(line, bad) == :error)

    # Who no longer waits is skipped.
    spawn(fn -> Serial.run(line, fn -> Process.sleep(200) end) end)
    Process.sleep(20)
    assert Serial.run(line, fn -> send(test, :late) end, 50) == :error
    assert Serial.run(line, fn -> :next end) == :next
    refute_received :late
  end
end

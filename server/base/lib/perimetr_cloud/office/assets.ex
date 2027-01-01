defmodule PerimetrCloud.Office.Assets do
  @moduledoc """
  The fixed files of the editor: scripts, styles, pictures, fonts.

  Files named in `ui-static.json` are the same for everybody and are served
  without a session, but only if every byte equals the pinned one. All others
  need a session. Answers that the engine itself calls public stay in memory.
  """
  use GenServer
  alias PerimetrCloud.Office.{Engine, Http}

  @pins_path Path.join(__DIR__, "ui-static.json")
  @external_resource @pins_path
  @pins @pins_path |> File.read!() |> Jason.decode!()
  # Only the files that the vendor's package for Windows has with other bytes.
  @windows_path Path.join(__DIR__, "ui-static-windows.json")
  @external_resource @windows_path
  @windows_pins Map.merge(@pins, @windows_path |> File.read!() |> Jason.decode!())

  @table __MODULE__
  @largest 16 * 1_048_576
  @items 2048
  @bytes 64 * 1_048_576

  @api "/web-apps/apps/api/documents/api.js"
  # Loaded before the page knows the build prefix.
  @plain [@api, "/sdkjs/word/sdk-all-min.js", "/sdkjs/word/sdk-all.js"]
  @warm [
    "/sdkjs/word/sdk-all-min.js",
    "/sdkjs/word/sdk-all.js",
    "/sdkjs/common/AllFonts.js",
    "/web-apps/apps/documenteditor/main/app.js",
    "/web-apps/apps/documenteditor/main/code.js",
    "/web-apps/apps/documenteditor/main/resources/css/app.css",
    "/web-apps/vendor/requirejs/require.js",
    "/web-apps/vendor/socketio/socket.io.min.js",
    "/web-apps/vendor/xregexp/xregexp-all-min.js",
    "/sdkjs/common/libfont/engine/fonts.wasm",
    "/sdkjs/common/spell/spell/spell.wasm",
    "/sdkjs/common/Charts/ChartStyles.js"
  ]

  @scripts ["application/javascript", "text/javascript", "application/x-javascript"]
  # For files that are checked by their type only.
  @types %{
    "js" => @scripts,
    "css" => ["text/css"],
    "svg" => ["image/svg+xml"],
    "png" => ["image/png"],
    "gif" => ["image/gif"],
    "webp" => ["image/webp"],
    "jpg" => ["image/jpeg"],
    "wasm" => ["application/wasm"],
    "woff" => ["font/woff", "application/font-woff"],
    "woff2" => ["font/woff2"],
    "ttf" => ["font/ttf", "application/x-font-ttf"]
  }
  # For pinned files. Any other kind must be `application/octet-stream`.
  @pinned_types @types
                |> Map.drop(["woff", "woff2", "ttf"])
                |> Map.merge(%{
                  "json" => ["application/json"],
                  "html" => ["text/html"],
                  "htm" => ["text/html"],
                  "jpeg" => ["image/jpeg"],
                  "template" => ["application/octet-stream", "text/plain"],
                  "txt" => ["text/plain"],
                  "ico" => ["image/x-icon", "image/vnd.microsoft.icon"],
                  "ttf" => ["font/ttf"],
                  "dic" => ["text/x-c"],
                  "md" => ["text/markdown"],
                  "map" => ["application/json"],
                  "ts" => ["video/mp2t"],
                  "pptx" => [
                    "application/vnd.openxmlformats-officedocument.presentationml.presentation"
                  ]
                })

  @doc "Takes other pins for tests."
  def start_link(pins) do
    :persistent_term.put(__MODULE__, pins || pins(:os.type()))
    GenServer.start_link(__MODULE__, nil, name: __MODULE__)
  end

  @doc "The SHA-256 of every pinned file in the package for this system."
  def pins({:win32, _}), do: @windows_pins
  def pins(_), do: @pins

  @doc "Forgets the files of the last engine and loads the large ones of this one."
  def reset(engine), do: GenServer.cast(__MODULE__, {:reset, engine})

  @doc "What a page may load ahead."
  def warm_paths(%{prefix: ""}), do: []
  def warm_paths(%{prefix: prefix}), do: Enum.map(@warm, &(prefix <> &1))

  @doc "Whether the path is one of the pinned files, which need no session."
  def pinned?(engine, path), do: digest(engine, path) != nil

  @doc "Whether the path can name a fixed file at all."
  def fixed?(engine, path), do: static?(path) or font?(engine, path)

  @doc "Whether `read/3` has it in memory."
  def kept?(engine, path, gzip), do: :ets.member(@table, {engine.prefix, path, gzip})

  @doc "`{:ok, body, type, headers, cache?}`, or `:error` if it is no such file."
  def read(engine, path, gzip) do
    key = {engine.prefix, path, gzip}

    case :ets.lookup(@table, key) do
      [{_, file}] ->
        :ets.insert(@table, {{:used, key}, tick()})
        answer(engine, path, file)

      [] ->
        with {:ok, file} <- load(engine, path, gzip) do
          if file.public, do: GenServer.cast(__MODULE__, {:keep, key, file})
          answer(engine, path, file)
        end
    end
  end

  # A client may keep a file for an hour if its path names the build, but never
  # api.js: it tells the name of the build.
  defp answer(engine, path, file) do
    if file.public or path not in warm_paths(engine) do
      cache =
        file.public and path != @api and not spell_worker?(path) and
          (path in @plain or built?(engine, path) or font?(engine, path) or pinned?(engine, path))

      {:ok, file.body, file.type, file.headers, cache}
    else
      :error
    end
  end

  # WebKit can start a process for a SharedWorker whose page has just closed and
  # never end it. The editor uses a worker of the page if the shared one fails.
  def spell_worker?(path),
    do: path |> without_query() |> String.ends_with?("/sdkjs/common/spell/spell/spell.js")

  def without_query(path), do: path |> String.split("?", parts: 2) |> hd()

  defp digest(engine, path) do
    pins = :persistent_term.get(__MODULE__)
    if path in @plain, do: pins[path], else: pins[inside(engine, path)]
  end

  @doc """
  The path as the engine knows it. The prefix of the build is only for browsers:
  it keeps the files of two builds apart.
  """
  def bare(engine, path), do: inside(engine, path) || path

  # The path below the prefix of this engine's build.
  defp inside(%{prefix: ""}, _), do: nil

  defp inside(%{prefix: prefix}, path) do
    if String.starts_with?(path, prefix <> "/"),
      do: binary_part(path, byte_size(prefix), byte_size(path) - byte_size(prefix))
  end

  # The generated fonts have three digits for a name.
  defp font?(engine, path), do: (inside(engine, path) || "") =~ ~r"\A/fonts/[0-9]{3}\z"

  defp built?(engine, path) do
    below = inside(engine, path) || ""

    String.starts_with?(below, ["/web-apps/apps/", "/web-apps/vendor/", "/sdkjs/"]) and
      static?(path)
  end

  defp static?(path) do
    byte_size(path) <= 512 and not String.contains?(path, ["..", "/./"]) and
      path =~
        ~r"\A/(?:[0-9]+\.[0-9]+\.[0-9]+[-.][A-Za-z0-9_]+/)?(?:web-apps/apps|web-apps/vendor|sdkjs|fonts|dictionaries)/(?:[A-Za-z0-9_.@-]+/)*[A-Za-z0-9_.@-]+\.(?:js|css|woff2?|ttf|svg|png|gif|jpg|webp|wasm)\z"
  end

  defp load(engine, path, gzip) do
    digest = digest(engine, path)
    # Nothing of the visitor's request takes part.
    headers = if gzip, do: [{"accept-encoding", "gzip"}], else: []

    with true <- digest != nil or fixed?(engine, path),
         {:ok, 200, headers, body} when body != "" <-
           Http.request(engine.socket, "GET", bare(engine, path), headers, nil, limit: @largest),
         true <- Enum.all?(~w(set-cookie location content-range), &(value(headers, &1) == "")),
         type = headers |> value("content-type") |> String.split(";") |> hd() |> String.trim(),
         # The engine guesses from the name: `123` was a kind of file once.
         type = if(font?(engine, path), do: "application/octet-stream", else: type),
         true <- type?(engine, path, type, digest),
         encoding = value(headers, "content-encoding"),
         true <- encoding == "" or (gzip and encoding == "gzip"),
         public = public?(headers),
         true <- digest == nil or public or path == @api,
         true <- digest == nil or intact?(body, encoding, digest, engine.prefix) do
      {body, encoding} = if gzip, do: packed(body, encoding, type), else: {body, encoding}
      more = if encoding == "", do: [], else: [{"content-encoding", encoding}]
      headers = [{"vary", "Accept-Encoding"} | more]
      {:ok, %{body: body, type: type, headers: headers, public: public}}
    else
      _ -> :error
    end
  end

  # The engine compresses nothing. Pictures are compressed already.
  defp packed(body, "", type) do
    if String.starts_with?(type, ["image/", "font/"]) and type != "image/svg+xml",
      do: {body, ""},
      else: {:zlib.gzip(body), "gzip"}
  end

  defp packed(body, encoding, _), do: {body, encoding}

  defp type?(engine, path, type, nil),
    do: font?(engine, path) or type in Map.fetch!(@types, extension(path))

  defp type?(_, path, type, _),
    do: type in Map.get(@pinned_types, extension(path), ["application/octet-stream"])

  defp extension(path), do: path |> String.split(".") |> List.last() |> String.downcase(:ascii)

  defp value(headers, name),
    do: headers |> Http.header(name) |> Enum.join(",") |> String.downcase()

  defp public?(headers) do
    policy = headers |> value("cache-control") |> String.split(",") |> Enum.map(&String.trim/1)

    Enum.sort(policy) == ["immutable", "max-age=31536000", "public"] and
      value(headers, "vary") in ["", "accept-encoding"] and Http.header(headers, "pragma") == []
  end

  @doc false
  def intact?(body, encoding, digest, prefix) do
    with {:ok, plain} <- plain(body, encoding) do
      # api.js names the prefix of the build. Everything else is pinned.
      plain =
        if prefix == "",
          do: plain,
          else: String.replace(plain, "const ver = '#{prefix}'", "const ver = '/VERSION'")

      :sha256 |> :crypto.hash(plain) |> Base.encode16(case: :lower) == digest
    else
      _ -> false
    end
  end

  defp plain(body, ""), do: if(byte_size(body) <= @largest, do: {:ok, body}, else: :error)

  defp plain(body, _) do
    z = :zlib.open()

    try do
      # Bytes after the end are an error.
      :ok = :zlib.inflateInit(z, 31, :error)
      result = inflate(z, :zlib.safeInflate(z, body), [], 0)
      :ok = :zlib.inflateEnd(z)
      result
    rescue
      _ -> :error
    after
      :zlib.close(z)
    end
  end

  defp inflate(z, {state, part}, all, size) do
    size = size + IO.iodata_length(part)

    cond do
      size > @largest -> raise ArgumentError
      state == :finished -> {:ok, IO.iodata_to_binary([all, part])}
      true -> inflate(z, :zlib.safeInflate(z, []), [all, part], size)
    end
  end

  defp tick, do: System.unique_integer([:monotonic])

  @impl true
  def init(_) do
    # Loading ahead is linked: it ends with the table, but its failure is not ours.
    Process.flag(:trap_exit, true)
    :ets.new(@table, [:named_table, :public, read_concurrency: true])
    {:ok, %{sizes: %{}, warm: nil}, {:continue, :engine}}
  end

  # If this process was replaced while the engine runs.
  @impl true
  def handle_continue(:engine, s) do
    with {:ok, engine} <- Engine.current(), do: reset(engine)
    {:noreply, s}
  end

  @impl true
  def handle_cast({:reset, engine}, s) do
    :ets.delete_all_objects(@table)
    if s.warm, do: Process.exit(s.warm, :kill)
    warm = spawn_link(fn -> for path <- warm_paths(engine), do: read(engine, path, true) end)
    {:noreply, %{s | sizes: %{}, warm: warm}}
  end

  def handle_cast({:keep, key, file}, s) do
    :ets.insert(@table, [{key, file}, {{:used, key}, tick()}])
    {:noreply, trim(%{s | sizes: Map.put(s.sizes, key, byte_size(file.body))})}
  end

  @impl true
  def handle_info({:EXIT, _, _}, s), do: {:noreply, s}

  # Drops what was not used for the longest time.
  defp trim(%{sizes: sizes} = s) do
    if map_size(sizes) > @items or sizes |> Map.values() |> Enum.sum() > @bytes do
      oldest = Enum.min_by(Map.keys(sizes), &:ets.lookup_element(@table, {:used, &1}, 2, 0))
      :ets.delete(@table, oldest)
      :ets.delete(@table, {:used, oldest})
      trim(%{s | sizes: Map.delete(sizes, oldest)})
    else
      s
    end
  end
end

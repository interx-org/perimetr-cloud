defmodule PerimetrCloud.External.Pages do
  @moduledoc """
  What people of clients see. The frame, the styles and most words are those of the site of
  the office. No name of anybody else is on these pages.
  """
  import PerimetrBase.HTML, only: [ht: 1, ht: 2]
  alias PerimetrBase.{ClientRules, DriveDocs, DriveFiles, HTML, I18n, Locale}

  @script_path Path.expand("../../../priv/guest.js", __DIR__)
  @external_resource @script_path
  @script File.read!(@script_path)

  # Where the pages of files ask, see `DriveFiles.view/5`.
  @addresses %{
    open: "/view?id=",
    content: "/content",
    download: "/download?id=",
    history: nil,
    folder: "/?folder=",
    upload: "/upload"
  }

  def addresses, do: @addresses

  @doc "A page in the frame of the site. `back` is where a change of the language leads."
  def page(content, ctx, nonce, back, notice \\ nil),
    do: HTML.render(:drive, content, ctx && ctx.user, nil, "", nonce, notice, back)

  def entry(nonce, notice \\ nil),
    do: HTML.render(:entry, "active", nil, nil, "", nonce, notice, "/")

  @doc "Why something is not shown, and the way back."
  def refusal(key, ctx, nonce) do
    text = ~s(<section><p>#{ht(key)}</p><a href="/">#{ht("guest.top")}</a></section>)
    page(text, ctx, nonce, "/")
  end

  def list(seen, waiting, nonce) do
    %{folder: folder, level: level, nodes: nodes} = seen
    writable = level in [:owner, :write]

    rows =
      cond do
        nodes != [] -> Enum.map_join(nodes, &row/1)
        folder == nil -> "<p>#{ht("guest.nothing")}</p>"
        true -> "<p>#{ht("drive.empty")}</p>"
      end

    hint =
      cond do
        writable -> "guest.write"
        level == :read -> "guest.read"
        nodes != [] -> "guest.way"
        true -> nil
      end

    uploads =
      if writable or Enum.any?(nodes, &changeable?/1),
        do: uploads(folder, writable, nonce)

    """
    #{way(seen)}<h1>#{if folder, do: "<bdi>#{h(folder.name)}</bdi>", else: ht("guest.home")}</h1>
    #{if hint, do: "<p>#{ht(hint)}</p>"}#{waiting(waiting)}
    <section>#{rows}#{next(seen)}</section>#{uploads}
    """
  end

  # From the top down to the folder that is open.
  defp way(%{folder: nil}), do: ""

  defp way(%{path: path}) do
    steps =
      for %{id: id, name: name} <- path,
          do: ~s( / <a href="/?folder=#{h(id)}"><bdi>#{h(name)}</bdi></a>)

    """
    <p class="path" role="navigation" aria-label="#{ht("guest.path")}">
    <a href="/">#{ht("guest.top")}</a>#{steps}</p>
    """
  end

  defp waiting([]), do: ""

  defp waiting(files) do
    names = for name <- files, do: "<li><bdi>#{h(name)}</bdi></li>"

    """
    <section class="file-note"><h2>#{ht("guest.waiting_title")}</h2><ul>#{names}</ul>
    <p>#{ht("guest.waiting")}</p></section>
    """
  end

  defp row(%{kind: :folder} = n) do
    """
    <div class="contact"><a href="/?folder=#{h(n.id)}"><bdi>#{h(n.name)}</bdi></a>
    <span>#{ht("drive.folder")}</span></div>
    """
  end

  defp row(n) do
    name = "<bdi>#{h(n.name)}</bdi>"

    {name, open} =
      cond do
        DriveFiles.kind(n.name) ->
          url = "/view?id=" <> h(n.id)

          {~s(<a href="#{url}">#{name}</a>),
           ~s(<a class="button" href="#{url}">#{ht("file.open")}</a>)}

        DriveDocs.mode(n.name) ->
          # The editor is opened by a form, so the name is a button that looks like a link.
          open = fn class, label ->
            """
            <form method="post" action="/open" class="#{class}"><input type="hidden" name="id" value="#{h(n.id)}">
            <button>#{label}</button></form>
            """
          end

          {open.("plain", name), open.("", ht("file.open"))}

        true ->
          {"<strong>#{name}</strong>", nil}
      end

    # The script shows it, and nothing else could use it.
    version =
      if changeable?(n),
        do: """
        <button type="button" class="secondary" data-file="#{h(n.id)}" data-version="#{h(n.version)}"
          data-name="#{h(n.name)}" hidden>#{ht("guest.version")}</button>
        """

    """
    <div class="contact file-row">#{name}<div class="actions">#{open}#{version}
    <a class="button secondary" href="/download?id=#{h(n.id)}" download>#{ht("file.download")}</a></div></div>
    """
  end

  defp changeable?(n), do: n.kind == :file and n.level in [:owner, :write]

  defp next(%{more: nil}), do: ""

  defp next(%{more: more, folder: folder}) do
    query = if(folder, do: [folder: folder.id], else: []) ++ [after: more]
    arrow = if Locale.direction() == "rtl", do: "←", else: "→"

    ~s(<p><a rel="next" href="/?#{h(URI.encode_query(query))}">#{ht("drive.next")} #{arrow}</a></p>)
  end

  @words ~w(cancelled changed done lost progress refused rename resume retry retrying
            signed_out skip taken taken_folder waits other_name over wrong_name)

  defp uploads(folder, writable, nonce) do
    words =
      for(word <- @words, into: %{}, do: {word, I18n.t("guest." <> word)})
      |> Map.merge(%{"cancel" => I18n.t("action.cancel"), "check" => I18n.t("drive.checking")})
      |> Jason.encode!()

    size = %{"size" => div(ClientRules.file_size(), 1_073_741_824)}

    form =
      if writable do
        """
        <h2>#{ht("guest.upload")}</h2><noscript><p>#{ht("guest.script")}</p></noscript>
        <form id="upload" class="row" hidden><label>#{ht("guest.choose")}
        <input type="file" multiple required aria-describedby="upload-hint"></label>
        <button>#{ht("drive.upload")}</button></form>
        <p id="upload-hint">#{ht("guest.hint", size)}</p>
        """
      end

    """
    <section id="uploads" data-folder="#{if writable, do: h(folder.id)}" data-words="#{h(words)}"
      #{if not writable, do: "hidden"}>#{form}
    <p id="uploads-state" role="status" hidden></p><ul class="records"></ul>
    <a class="button" id="uploads-show" hidden href="/">#{ht("guest.show")}</a></section>
    <script nonce="#{h(nonce)}">#{@script}</script>
    """
  end

  defp h(v), do: Phoenix.HTML.html_escape(v || "") |> Phoenix.HTML.safe_to_string()
end

defmodule PerimetrBase.Locale do
  @moduledoc false

  @languages [
    {"ru", "Русский"},
    {"en", "English"},
    {"tr", "Türkçe"},
    {"zh", "中文"},
    {"fr", "Français"},
    {"de", "Deutsch"},
    {"es", "Español"},
    {"pt", "Português"},
    {"ar", "العربية"}
  ]
  @codes Enum.map(@languages, &elem(&1, 0))
  @range ~r/\A[ \t]*([a-z]{2})(?:-[a-z0-9]{1,8})*(?:[ \t]*;[ \t]*q[ \t]*=[ \t]*(1(?:\.0{0,3})?|0(?:\.\d{0,3})?|\.\d{1,3}))?[ \t]*\z/i

  def languages, do: @languages
  def supported?(code), do: code in @codes
  def cookie(port), do: "_perimetr_language_#{port}"

  @cookie_options [path: "/", http_only: true, same_site: "Strict"]
  def preference("auto"), do: {:delete, @cookie_options}

  def preference(code) when code in @codes,
    do: {:set, code, [max_age: 31_536_000] ++ @cookie_options}

  def preference(_), do: :invalid

  def resolve(code, _) when code in @codes, do: {code, code}
  def resolve(_, headers), do: {negotiate(headers), "auto"}

  def negotiate([]), do: "ru"

  def negotiate(headers) do
    headers
    |> Enum.flat_map(&:binary.split(&1, ",", [:global]))
    |> Enum.reduce({0, "en"}, fn item, {best, _} = prev ->
      {weight, code} = parse_range(item)
      if weight > best and supported?(code), do: {weight, code}, else: prev
    end)
    |> elem(1)
  end

  defp parse_range(item) do
    case Regex.run(@range, item) do
      [_, tag] ->
        {1000, String.downcase(tag, :ascii)}

      [_, tag, "1" <> _] ->
        {1000, String.downcase(tag, :ascii)}

      [_, tag, q] ->
        fraction = q |> String.trim_leading("0") |> String.trim_leading(".")
        {String.to_integer(String.pad_trailing(fraction, 3, "0")), String.downcase(tag, :ascii)}

      _ ->
        {0, nil}
    end
  end

  def current, do: elem(Process.get(__MODULE__, {"ru", "auto"}), 0)
  def choice, do: elem(Process.get(__MODULE__, {"ru", "auto"}), 1)
  def direction, do: if(current() == "ar", do: "rtl", else: "ltr")

  # A connected LiveView owns its process. The disconnected render uses the
  # enclosing request's scope, including its explicit/automatic choice.
  def mount(code) when code in @codes, do: Process.put(__MODULE__, {code, code})
  def mount(_), do: Process.delete(__MODULE__)

  def with_locale({code, _} = locale, fun) when code in @codes do
    previous = Process.put(__MODULE__, locale)

    try do
      fun.()
    after
      if previous, do: Process.put(__MODULE__, previous), else: Process.delete(__MODULE__)
    end
  end

  @id ~r/\A[1-9][0-9]{0,17}\z/
  @node ~r/\A[0-9a-f]{32}\z/
  @tabs ~w(entities offices departments positions staff organization)

  # Only rebuild read-only routes. Search text, POST fields, fragments and
  # arbitrary query strings must never travel through the language form.
  def destination(path, _) when path in ["/", "/audit", "/password"], do: path

  def destination("/manage", %{"catalog" => tab} = params) when tab in @tabs do
    extras =
      case tab do
        "staff" -> [{"department_id", @id}]
        "organization" -> []
        _ -> [{"edit", @id}]
      end

    with_params("/manage?catalog=" <> tab, params, extras, "&")
  end

  def destination("/manage", _), do: "/manage"

  def destination(path, _) when path in ["/clients", "/clients/folders"], do: path

  def destination("/clients/journal", params),
    do:
      with_params("/clients/journal", params, [
        {"client", @id},
        {"before", ~r/\A\d{1,12}-\d{1,18}\z/}
      ])

  def destination("/clients/" <> id = path, _) do
    if Regex.match?(@id, id), do: path, else: "/"
  end

  def destination("/employees/new", params),
    do: with_params("/employees/new", params, [{"department_id", @id}])

  def destination("/employees/" <> id = path, _) do
    if Regex.match?(@id, id), do: path, else: "/"
  end

  def destination("/drive", %{"q" => q}) when q not in [nil, ""], do: "/drive"

  def destination("/drive", params),
    do: with_params("/drive", params, [{"folder", @node}, {"after", @node}])

  def destination("/drive/open", %{"id" => id}) when is_binary(id) do
    if Regex.match?(@node, id), do: "/drive/open?id=" <> id, else: "/drive"
  end

  def destination("/drive/history", %{"id" => id} = params) when is_binary(id) do
    if Regex.match?(@node, id),
      do:
        with_params(
          "/drive/history?id=" <> id,
          params,
          [{"after", ~r/\A[0-9]{1,10}\z/}, {"all", ~r/\A1\z/}],
          "&"
        ),
      else: "/drive"
  end

  def destination("/drive/clients", _), do: "/drive/clients"

  def destination("/drive/person", %{"id" => id}) when is_binary(id) do
    if Regex.match?(@id, id), do: "/drive/person?id=" <> id, else: "/drive"
  end

  def destination("/drive/" <> page, %{"id" => id} = params)
      when page in ["access", "move"] and is_binary(id) do
    if Regex.match?(@node, id),
      do: with_params("/drive/#{page}?id=" <> id, params, [{"to", @node}], "&"),
      else: "/drive"
  end

  def destination(_, _), do: "/"

  defp with_params(path, params, fields, separator \\ "?") do
    query =
      for {key, format} <- fields,
          value = params[key],
          is_binary(value),
          Regex.match?(format, value),
          do: key <> "=" <> value

    if query == [], do: path, else: path <> separator <> Enum.join(query, "&")
  end

  def return_path(value, tab \\ nil)

  def return_path(value, tab) when is_binary(value) and byte_size(value) <= 256 do
    [path | query] = String.split(value, "?", parts: 2)
    params = URI.decode_query(List.first(query) || "")

    if tab in @tabs and tab != params["catalog"],
      do: destination(path, %{"catalog" => tab}),
      else: destination(path, params)
  end

  def return_path(_, _), do: "/"
end

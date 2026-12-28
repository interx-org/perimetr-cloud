defmodule PerimetrCloud.Office.Preview do
  @moduledoc """
  Pictures of the pages of a Word, Excel or PDF file, drawn by the engine.
  """
  alias PerimetrCloud.Office.{Converter, Engine, Package, Serial}

  @queue PerimetrCloud.Office.Previews
  @input 12 * 1_048_576
  @output 24 * 1_048_576
  @page 8 * 1_048_576
  @main %{"docx" => "word/document.xml", "xlsx" => "xl/workbook.xml"}

  @doc "`{:ok, [png]}` or `:error`. One file at a time; a long queue is an error."
  def render(kind, data) do
    with true <- valid?(kind, data),
         {:ok, engine} <- Engine.current(),
         {:ok, pages} <- Serial.run(@queue, fn -> convert(engine, kind, data) end, 50_000) do
      {:ok, pages}
    else
      _ -> :error
    end
  end

  @doc "Whether the file may be given to the engine at all."
  def valid?(_, data) when byte_size(data) not in 1..@input, do: false
  def valid?("pdf", data), do: String.starts_with?(data, "%PDF-")

  def valid?(kind, data) do
    with "PK\x03\x04" <> _ <- data,
         {:ok, entries} <- Package.entries(data, 4096, 96 * 1_048_576) do
      names = Enum.map(entries, & &1.name)

      @main[kind] in names and "[Content_Types].xml" in names and
        not Enum.any?(names, &String.contains?(&1, "\\"))
    else
      _ -> false
    end
  end

  defp convert(engine, kind, data) do
    params = %{
      outputtype: "png",
      thumbnail: %{first: false, aspect: 1, width: 1550, height: 2000}
    }

    params =
      if kind == "xlsx",
        do:
          Map.put(params, :spreadsheetLayout, %{fitToWidth: 1, fitToHeight: 0, gridLines: true}),
        else: params

    with {:ok, result} <- Converter.run(engine, kind, data, params, limit: @output, time: 43_000),
         do: pages(result)
  end

  @doc "The pages of a converter answer in their order."
  def pages("PK\x03\x04" <> _ = data) do
    with {:ok, entries} <- Package.entries(data, 24, @output - 1 - 4 * 24),
         names = for(n <- 1..length(entries), do: "image#{n}.png"),
         true <- Enum.sort(names) == entries |> Enum.map(& &1.name) |> Enum.sort(),
         true <- Enum.all?(entries, &(&1.size <= @page)) do
      by_name = Map.new(entries, &{&1.name, &1})
      {:ok, for(name <- names, do: Package.read!(data, by_name[name]))}
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  def pages(<<137, "PNG\r\n", 26, 10, _::binary>> = data) when byte_size(data) <= @page,
    do: {:ok, [data]}

  def pages(_), do: :error
end

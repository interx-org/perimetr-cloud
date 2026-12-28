defmodule PerimetrCloud.Office.Legacy do
  @moduledoc """
  The old formats of Word, Excel and PowerPoint. The engine only shows them. For an
  edit it makes a file of the new format, the old file stays as it is.
  """
  import Bitwise, only: [band: 2]
  alias PerimetrCloud.Office.{Converter, Engine, Ole, Package, Serial}

  @queue PerimetrCloud.Office.Conversions
  @new %{"doc" => "docx", "xls" => "xlsx", "ppt" => "pptx"}
  @block 1_048_576
  @input 50 * 1_048_576
  # The engine opens no larger file.
  @output 100 * 1_048_576
  @time 100_000
  # Someone may convert a large file just now.
  @wait 150_000

  # What programs save under these names, too, and the engine reads.
  @others %{"doc" => ~w(rtf docx html), "xls" => ~w(xlsx), "ppt" => ~w(pptx)}
  @streams %{
    "WordDocument" => "doc",
    "Workbook" => "xls",
    "Book" => "xls",
    "PowerPoint Document" => "ppt"
  }
  @main %{
    "word/document.xml" => "docx",
    "xl/workbook.xml" => "xlsx",
    "ppt/presentation.xml" => "pptx"
  }

  @doc "The extension of the new format, or nil for any other file."
  def new(ext), do: @new[ext]

  @doc "The largest file that is converted."
  def limit, do: @input

  @doc """
  The new file beside the one of the grant `cap`: `{:ok, %{id, name, made}}`. If one
  was already made from this version, it is that one. `macros` says that the person
  knows that they get lost. Otherwise `{:error, reason}`, and nothing was made.
  """
  def make(drive, cap, macros) do
    with {:ok, %{size: size, name: name}} <- drive.(:info, cap, %{}),
         ext = ext(name),
         true <- is_map_key(@new, ext),
         {:ok, state} <- drive.(:converted, cap, %{}) do
      cond do
        state.copy -> {:ok, Map.put(state.copy, :made, false)}
        not state.write -> {:error, :no_right}
        size > @input -> {:error, :large}
        true -> wait(fn -> make(drive, cap, ext, size, macros) end)
      end
    else
      _ -> {:error, :changed}
    end
  end

  # One at a time, and the second of two clicks finds the file of the first.
  defp wait(work) do
    work = fn ->
      try do
        work.()
      catch
        _, _ -> {:error, :failed}
      end
    end

    with :error <- Serial.run(@queue, work, @wait), do: {:error, :busy}
  end

  defp make(drive, cap, ext, size, macros) do
    with {:ok, %{copy: nil}} <- drive.(:converted, cap, %{}),
         {:ok, data} <- read(drive, cap, size),
         {:ok, old} <- known(__MODULE__.inspect(ext, data)),
         :ok <- if(old.protected, do: {:error, :password}, else: :ok),
         :ok <- if(old.macros and not macros, do: {:error, :macros}, else: :ok),
         {:ok, new} <- convert(old, @new[ext], data) do
      with {:error, reason} <- drive.(:convert, cap, %{data: new}),
           do: {:error, refused(reason)}
    else
      {:ok, %{copy: copy}} -> {:ok, Map.put(copy, :made, false)}
      {:error, reason} when reason in [:password, :macros, :failed] -> {:error, reason}
      _ -> {:error, :changed}
    end
  end

  defp refused(reason) when reason in [:too_many, :no_space], do: reason
  defp refused(reason) when reason in [:unavailable, :busy], do: :failed
  defp refused(_), do: :changed

  defp known(:error), do: {:error, :failed}
  defp known(result), do: result

  @doc "The whole file of a grant."
  def read(drive, cap, size) do
    Enum.reduce_while(0..(size - 1)//@block, {:ok, []}, fn at, {:ok, parts} ->
      case drive.(:read, cap, %{offset: at}) do
        {:ok, %{data: data}} when byte_size(data) == min(size - at, @block) ->
          {:cont, {:ok, [parts, data]}}

        {:error, _} = error ->
          {:halt, error}

        _ ->
          {:halt, {:error, :unavailable}}
      end
    end)
    |> case do
      {:ok, parts} -> {:ok, IO.iodata_to_binary(parts)}
      error -> error
    end
  end

  # It is of the new format already, only its name is old.
  defp convert(%{type: new, macros: false}, new, data), do: checked(new, data)

  defp convert(%{type: type}, new, data) do
    with {:ok, engine} <- Engine.current(),
         {:ok, result} <-
           Converter.run(engine, type, data, %{outputtype: new}, limit: @output, time: @time),
         do: checked(new, result),
         else: (_ -> {:error, :failed})
  end

  defp checked(new, data),
    do: if(match?({:ok, _}, Package.parts(new, data)), do: {:ok, data}, else: {:error, :failed})

  defp ext(name),
    do: name |> Path.extname() |> String.trim_leading(".") |> String.downcase(:ascii)

  @doc """
  `{:ok, %{type, protected, macros}}` for a file with the extension `ext`, or
  `:error` if its content is something else or damaged. The type is the one of the
  content.
  """
  def inspect(ext, <<0xD0CF11E0A1B11AE1::64, _::binary>> = data) do
    with {:ok, file} <- Ole.open(data) do
      names = Ole.names(file)

      cond do
        # A file of a new format with a password, whatever it is.
        "EncryptedPackage" in names -> {:ok, %{type: ext, protected: true, macros: false}}
        Enum.any?(names, &(@streams[&1] == ext)) -> {:ok, old(ext, file)}
        true -> :error
      end
    end
  end

  def inspect(ext, data) do
    type = other(data)

    if type in @others[ext],
      do: {:ok, %{type: type, protected: false, macros: macros?(type, data)}},
      else: :error
  end

  defp other("{\\rtf" <> _), do: "rtf"

  defp other("PK\x03\x04" <> _ = data),
    do:
      Enum.find_value(@main, fn {part, type} ->
        if :binary.match(data, part) != :nomatch, do: type
      end)

  defp other(data) do
    start = binary_part(data, 0, min(byte_size(data), 1024))

    if start =~ ~r/\A(?:\xEF\xBB\xBF)?\s*(?:<!--.*?-->\s*)*<(?:!doctype\s+html|html)[\s>]/is,
      do: "html"
  end

  defp macros?(type, data) when type in ["docx", "xlsx", "pptx"],
    do: :binary.match(data, "vbaProject.bin") != :nomatch

  defp macros?(_, _), do: false

  defp old(ext, file) do
    {protected, macros} = look(ext, file)
    vba = Enum.any?(Ole.all(file), &(&1 in ["VBA", "_VBA_PROJECT", "_VBA_PROJECT_CUR"]))
    %{type: ext, protected: protected, macros: macros or vba}
  end

  defp look("doc", file) do
    case Ole.read(file, "WordDocument", 12) do
      <<_::binary-size(10), flags::little-16>> -> {band(flags, 0x0100) != 0, false}
      _ -> {false, false}
    end
  end

  # The sheets are listed before the texts, so the beginning is enough.
  defp look("xls", file) do
    data = Ole.read(file, "Workbook", 8 * 1_048_576) || Ole.read(file, "Book", 8 * 1_048_576)
    records(data || "", {false, false})
  end

  defp look("ppt", file) do
    protected =
      "EncryptedSummary" in Ole.names(file) or
        match?(
          <<_::binary-size(12), 0xF3D1C4DF::little-32, _::binary>>,
          Ole.read(file, "Current User")
        )

    # The record that names the storage of the macros, if there are any.
    data = Ole.read(file, "PowerPoint Document") || ""
    mark = <<0x3FF::little-16, 0x14::little-32, 2::little-16, 0x400::little-16, 0xC::little-32>>

    macros =
      data
      |> :binary.matches(mark)
      |> Enum.any?(fn {at, size} ->
        match?(<<_::binary-size(^at + ^size), _::32, 1::little-32, _::binary>>, data)
      end)

    {protected, macros}
  end

  # FILEPASS, and BOUNDSHEET for a sheet of Excel 4 macros or a module.
  defp records(<<0x2F::little-16, n::little-16, _::binary-size(n), _::binary>>, {_, macros}),
    do: {true, macros}

  defp records(<<0x0A::little-16, _::binary>>, found), do: found

  defp records(
         <<0x85::little-16, n::little-16, sheet::binary-size(n), rest::binary>>,
         {p, macros}
       ),
       do:
         records(
           rest,
           {p, macros or match?(<<_::40, kind, _::binary>> when kind in [1, 6], sheet)}
         )

  defp records(<<_::16, n::little-16, _::binary-size(n), rest::binary>>, found),
    do: records(rest, found)

  defp records(_, found), do: found
end

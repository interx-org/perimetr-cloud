defmodule PerimetrCloud.Office.Pdf do
  @moduledoc """
  What must be known about a PDF before and after an edit. Nothing is unpacked.

  The engine adds its changes as a new section to the end of the file.
  """
  # Longer than any of the marks below in a usual file.
  @overlap 256
  @space "[\\x00\\t\\n\\f\\r ]"
  @encrypted Regex.compile!("/Encrypt#{@space}*(?:<<|[0-9]+#{@space}+[0-9]+#{@space}+R)")
  # The bytes that a signature covers. They can only stand outside of any stream.
  @signed Regex.compile!("/ByteRange#{@space}*\\[")

  @doc """
  Why the file must not be edited: `:encrypted`, `:signed` or nil. An edit would
  destroy the signature. Takes the file block by block, `{nil, ""}` at first.
  """
  def protection({:encrypted, _}, _), do: {:encrypted, ""}

  def protection({known, tail}, block) do
    data = tail <> block

    found =
      cond do
        data =~ @encrypted -> :encrypted
        data =~ @signed -> :signed
        true -> known
      end

    size = min(byte_size(data), @overlap)
    {found, :binary.copy(binary_part(data, byte_size(data) - size, size))}
  end

  @doc "Whether the file has its end, and the end leads to a last section with a root."
  def whole?("%PDF-" <> _ = data) do
    size = byte_size(data)
    tail = binary_part(data, max(0, size - 1024), min(size, 1024))

    with [_, at] <- Regex.run(~r/startxref\s+([0-9]{1,10})\s+%%EOF\s*\z/, tail),
         at when at < size <- String.to_integer(at) do
      section = binary_part(data, at, size - at)

      section =~ ~r/\A\s*(?:xref\s|[0-9]+\s+[0-9]+\s+obj)/ and
        :binary.match(section, "/Root") != :nomatch
    else
      _ -> false
    end
  end

  def whole?(_), do: false
end

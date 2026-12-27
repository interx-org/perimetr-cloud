defmodule PerimetrBase.Position do
  @moduledoc false

  # Descriptions of existing directory visibility only. No authorization code
  # consumes these values.
  @proposals [
    {"office_contacts", "proposal.office_contacts"},
    {"all_contacts", "proposal.all_contacts"}
  ]
  @keys Enum.map(@proposals, &elem(&1, 0))
  @limits %{"category" => 256, "responsibilities" => 2048, "instruction" => 4096}
  def proposals, do: @proposals

  def review_token(row), do: "#{row["id"]}:#{row["catalog_version"]}"

  def review(row, acknowledgements) do
    cond do
      row["details"]["status"] != "active" -> :stale
      is_nil(acknowledgements) -> :position_review
      acknowledgements == [review_token(row)] -> :ok
      true -> :stale
    end
  end

  def validate(%{"name" => name} = params) do
    details = Map.get(params, "details", %{})

    with true <- title?(name),
         true <- valid_fields?(details, 1),
         status when status in ["active", "archived"] <- Map.get(details, "status", "active") do
      selected = Map.get(details, "proposals", [])
      values = %{"status" => status, "proposals" => Enum.filter(@keys, &(&1 in selected))}

      data =
        for {key, _} <- @limits,
            raw = details[key],
            text = raw |> String.replace("\r\n", "\n") |> String.trim(),
            text != "",
            into: values,
            do: {key, text}

      {:ok, String.trim(name), data}
    else
      _ -> :error
    end
  end

  def validate(_), do: :error

  def title?(name), do: text?(name, 256, false) and String.trim(name) != ""

  def draft(params) do
    details = Map.get(params, "details", %{})
    name = Map.get(params, "name", "")

    if text?(name, 1024, false) and valid_fields?(details, 4),
      do: %{"name" => name, "details" => details}
  end

  defp valid_fields?(details, scale) do
    is_map(details) and
      Enum.all?(details, fn
        {"proposals", ids} ->
          proposals?(ids)

        {"status", value} ->
          value in ["active", "archived"]

        {key, value} when is_map_key(@limits, key) ->
          text?(value, @limits[key] * scale, key != "category")

        _ ->
          false
      end)
  end

  defp proposals?(["" | ids]), do: choices?(ids)
  defp proposals?(ids), do: choices?(ids)

  defp choices?(ids),
    do:
      is_list(ids) and length(ids) <= length(@keys) and Enum.all?(ids, &(&1 in @keys)) and
        Enum.uniq(ids) == ids

  defp text?(v, max, multiline) do
    is_binary(v) and byte_size(v) <= max and String.valid?(v) and
      not Regex.match?(
        ~r/[[:cntrl:]]/u,
        if(multiline, do: String.replace(v, ["\r\n", "\n", "\t"], ""), else: v)
      )
  end
end

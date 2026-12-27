defmodule PerimetrBase.Structure do
  @moduledoc false

  @scalars ~w(entity_id primary_office_id supervisor_id)
  @empty %{
    "entity_id" => "",
    "primary_office_id" => "",
    "supervisor_id" => "",
    "extra_department_ids" => []
  }
  def empty, do: @empty

  def errors,
    do: [
      :structure_invalid,
      :structure_target,
      :primary_office,
      :extra_department,
      :supervisor_cycle
    ]

  # Check the effective profile, including legacy edits omitting all four fields.
  def validate(changes, saved, offices, department) when is_map(changes) do
    clean = draft(changes)
    links = @empty |> Map.merge(saved) |> Map.merge(clean)

    cond do
      map_size(clean) != map_size(changes) or length(links["extra_department_ids"]) > 64 ->
        {:error, :structure_invalid}

      links["primary_office_id"] != "" and links["primary_office_id"] not in offices ->
        {:error, :primary_office}

      department in links["extra_department_ids"] ->
        {:error, :extra_department}

      true ->
        {:ok, links}
    end
  end

  def validate(_, _, _, _), do: {:error, :structure_invalid}

  # Keep only bounded, renderable controls for correction. Dropping a malformed
  # key is safe for a draft only. Validation above rejects the entire write.
  def draft(params) when is_map(params) do
    Enum.reduce(params, %{}, fn
      {key, value}, acc when key in @scalars ->
        if value == "" or id?(value), do: Map.put(acc, key, value), else: acc

      {"extra_department_ids" = key, values}, acc when is_list(values) ->
        ids =
          case values do
            ["" | rest] -> rest
            _ -> values
          end

        # Allow correction of an oversized selection within the form body limit.
        if length(ids) <= 1024 and Enum.all?(ids, &id?/1) and Enum.uniq(ids) == ids,
          do: Map.put(acc, key, Enum.sort_by(ids, &String.to_integer/1)),
          else: acc

      _, acc ->
        acc
    end)
  end

  def draft(_), do: %{}

  defp id?(value),
    do:
      is_binary(value) and byte_size(value) <= 18 and
        Regex.match?(~r/\A[1-9][0-9]*\z/, value)

  # Each person has at most one outgoing edge. Mark completed chains so a
  # long reporting hierarchy can be verified in linear time at startup.
  def acyclic?(parents) do
    Enum.reduce_while(Map.keys(parents), MapSet.new(), fn id, done ->
      case walk(id, parents, done, MapSet.new()) do
        :cycle -> {:halt, false}
        visited -> {:cont, visited}
      end
    end) != false
  end

  defp walk(id, parents, done, path) do
    cond do
      is_nil(id) or MapSet.member?(done, id) -> MapSet.union(done, path)
      MapSet.member?(path, id) -> :cycle
      true -> walk(parents[id], parents, done, MapSet.put(path, id))
    end
  end
end

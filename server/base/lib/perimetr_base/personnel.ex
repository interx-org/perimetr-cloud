defmodule PerimetrBase.Personnel do
  @moduledoc false

  @dates ~w(birth_date hire_date termination_date)
  @groups [
    {"personnel.personal",
     [
       {"surname", "personnel.surname"},
       {"given_name", "personnel.given_name"},
       {"patronymic", "personnel.patronymic"},
       {"birth_date", "personnel.birth_date"}
     ]},
    {"personnel.communication",
     [
       {"extension", "personnel.extension"},
       {"telegram", "personnel.telegram"},
       {"whatsapp", "personnel.whatsapp"},
       {"max", "personnel.max"}
     ]},
    {"personnel.work",
     [
       {"personnel_number", "personnel.personnel_number"},
       {"hire_date", "personnel.hire_date"},
       {"termination_date", "personnel.termination_date"},
       {"work_schedule", "personnel.work_schedule"}
     ]}
  ]
  @fields for {_, group} <- @groups, {key, _} <- group, do: key
  def groups, do: @groups
  def date_field?(key), do: key in @dates

  def validate(changes, saved \\ %{}) do
    with true <- is_map(changes),
         merged = Map.merge(saved, changes),
         true <- Enum.all?(merged, &safe?(&1, 256)) do
      data =
        for {key, raw} <- merged,
            value = String.trim(raw),
            value != "",
            into: %{},
            do: {key, value}

      if dates_valid?(data), do: {:ok, data}, else: :error
    else
      _ -> :error
    end
  end

  # Allow incomplete dates and up to 256 four-byte characters during correction.
  def draft(data) when is_map(data) do
    fields = Map.filter(data, &safe?(&1, 1024))
    if fields != %{} or data == %{}, do: fields
  end

  def draft(_), do: nil

  defp safe?({key, value}, limit) do
    key in @fields and is_binary(value) and byte_size(value) <= limit and
      String.valid?(value) and not Regex.match?(~r/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u, value)
  end

  defp dates_valid?(data) do
    birth = data["birth_date"]
    hire = data["hire_date"]
    last = data["termination_date"]

    # Canonical four-digit ISO dates sort chronologically.
    Enum.all?(@dates, &date?(data[&1])) and
      (is_nil(birth) or is_nil(hire) or birth < hire) and
      (is_nil(birth) or is_nil(last) or birth < last) and
      (is_nil(hire) or is_nil(last) or hire <= last)
  end

  defp date?(nil), do: true

  defp date?(value) do
    case Date.from_iso8601(value) do
      {:ok, date} -> date.year > 0 and Date.to_iso8601(date) == value
      _ -> false
    end
  end
end

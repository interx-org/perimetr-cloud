defmodule PerimetrBase.Organization do
  @moduledoc false

  @fields ~w(activity site domain phone email country timezone language currency work_start work_end)
  @days ~w(1 2 3 4 5 6 7)
  @zones ~w(UTC Europe/Kaliningrad Europe/Moscow Europe/Samara Europe/Volgograd
    Asia/Yekaterinburg Asia/Omsk Asia/Novosibirsk Asia/Krasnoyarsk Asia/Irkutsk
    Asia/Yakutsk Asia/Vladivostok Asia/Magadan Asia/Kamchatka Europe/Minsk
    Asia/Almaty Asia/Bishkek Asia/Tashkent Asia/Yerevan Asia/Tbilisi Asia/Baku
    Europe/Istanbul Europe/Berlin Europe/London Asia/Dubai Asia/Shanghai America/New_York)
  @languages [{"ru", "language.ru"}, {"en", "language.en"}, {"kk", "language.kk"}]
  @currencies ~w(RUB BYN KZT KGS UZS AMD GEL AZN TRY EUR USD GBP AED CNY)
  @time ~r/\A(?:[01][0-9]|2[0-3]):[0-5][0-9]\z/
  @domain ~r/\A(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}\z/i

  def zones, do: @zones
  def languages, do: @languages
  def currencies, do: @currencies
  def days, do: Enum.zip(@days, ~w(day.mon day.tue day.wed day.thu day.fri day.sat day.sun))

  def defaults do
    @fields |> Map.new(&{&1, ""}) |> Map.merge(%{"language" => "ru", "working_days" => []})
  end

  def validate(params) do
    version = params["version"]
    name = params["name"]
    metadata = Map.merge(defaults(), Map.take(params, ["working_days" | @fields]))

    cond do
      not (is_binary(version) and byte_size(version) <= 18 and
               Regex.match?(~r/\A[1-9][0-9]*\z/, version)) ->
        {:error, "version"}

      not text?(name) or String.trim(name) == "" ->
        {:error, "name"}

      true ->
        with {:ok, metadata} <- normalize(metadata) do
          {:ok, String.trim(name), String.to_integer(version), metadata}
        end
    end
  end

  def valid_metadata?(data) when is_map(data) do
    Map.keys(data) |> Enum.sort() == Enum.sort(["working_days" | @fields]) and
      normalize(data) == {:ok, data}
  end

  def valid_metadata?(_), do: false

  # Keep incomplete input across tab changes, without accepting arbitrary event data.
  def draft(params) do
    fields = Map.take(params, ["name", "version" | @fields])
    days = Map.get(params, "working_days", [])

    if valid_days?(days) and
         Enum.all?(fields, fn {_, value} ->
           is_binary(value) and byte_size(value) <= 1024 and String.valid?(value)
         end) do
      Map.put(fields, "working_days", days)
    end
  end

  defp normalize(data) do
    days = data["working_days"]

    invalid =
      Enum.find(@fields, fn key ->
        value = data[key]
        not text?(value) or not valid?(key, String.trim(value))
      end)

    cond do
      invalid ->
        {:error, invalid}

      not valid_days?(days) ->
        {:error, "working_days"}

      true ->
        fields = Map.new(@fields, &{&1, String.trim(data[&1])})
        start = fields["work_start"]
        finish = fields["work_end"]

        cond do
          start == "" and finish != "" ->
            {:error, "work_end"}

          start != "" and start >= finish ->
            {:error, "work_start"}

          true ->
            {:ok,
             fields
             |> Map.update!("domain", &String.downcase/1)
             |> Map.put("working_days", Enum.sort(days))}
        end
    end
  end

  defp text?(s),
    do:
      is_binary(s) and byte_size(s) <= 256 and String.valid?(s) and
        not Regex.match?(~r/[[:cntrl:]]/u, s)

  defp valid_days?(days),
    do:
      is_list(days) and length(days) <= 7 and
        Enum.all?(days, &(&1 in @days)) and Enum.uniq(days) == days

  def valid_contact?(key, value) when key in ~w(phone email site timezone), do: valid?(key, value)

  defp valid?("language", value), do: List.keymember?(@languages, value, 0)
  defp valid?(_, ""), do: true
  defp valid?("timezone", value), do: value in @zones
  defp valid?("currency", value), do: value in @currencies
  defp valid?(key, value) when key in ["work_start", "work_end"], do: Regex.match?(@time, value)
  defp valid?("domain", value), do: byte_size(value) <= 253 and Regex.match?(@domain, value)

  defp valid?("site", value) do
    case URI.new(value) do
      {:ok, %URI{scheme: scheme, userinfo: nil, host: host, port: port}}
      when scheme in ["http", "https"] and is_binary(host) and port in 1..65535 ->
        host != "" and valid?("domain", host)

      _ ->
        false
    end
  end

  defp valid?("email", value) do
    case String.split(value, "@") do
      [local, domain] when byte_size(local) <= 64 ->
        Regex.match?(~r/\A[a-zA-Z0-9_+%-]+(?:\.[a-zA-Z0-9_+%-]+)*\z/, local) and
          Regex.match?(@domain, domain)

      _ ->
        false
    end
  end

  defp valid?("phone", value),
    do:
      Regex.match?(~r/\A\+?[0-9() -]{3,32}\z/, value) and
        byte_size(String.replace(value, ~r/[^0-9]/, "")) in 3..15

  defp valid?(key, _) when key in ["country", "activity"], do: true
end

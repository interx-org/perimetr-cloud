defmodule PerimetrBase.HTTPSStatus do
  @moduledoc false
  @max_bytes 1024
  @warning_days 14

  def read(dir, today \\ Date.utc_today()) do
    path = Path.join(dir, "https-status.json")

    # Keep reads bounded even if the launcher replaces the file after lstat.
    with {:ok, %{type: :regular, links: 1, size: size}} when size in 1..@max_bytes <-
           File.lstat(path),
         {:ok, json} when is_binary(json) and byte_size(json) <= @max_bytes <-
           File.open(path, [:read, :binary], &IO.binread(&1, @max_bytes + 1)),
         {:ok, %Jason.OrderedObject{values: [_, _] = pairs}} <-
           Jason.decode(json, objects: :ordered_objects),
         %{"status" => status, "expires" => expires}
         when status in ~w(ok renewal_failed expiring rollback) and byte_size(expires) == 10 <-
           Map.new(pairs),
         {:ok, %Date{year: year} = date} when year > 0 <- Date.from_iso8601(expires) do
      cond do
        status != "ok" -> {status, expires}
        Date.diff(date, today) <= @warning_days -> {"expiring", expires}
        true -> nil
      end
    else
      _ -> :unavailable
    end
  end
end

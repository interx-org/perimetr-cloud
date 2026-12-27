defmodule PerimetrBase.Catalog do
  @moduledoc false
  alias PerimetrBase.Organization

  @bank_groups (for i <- 1..3 do
                  {{"group.bank", i},
                   [
                     {"bank_#{i}", "field.bank"},
                     {"bic_#{i}", "field.bic"},
                     {"account_#{i}", "field.account"},
                     {"correspondent_#{i}", "field.correspondent"}
                   ]}
                end)
  @contacts [{"phone", "field.phone"}, {"email", "field.email"}]
  @manager {"manager_id", "field.manager"}
  @groups %{
    "entities" =>
      [
        {"group.registration",
         [
           {"entity_type", "field.entity_type"},
           {"full_name", "field.full_name"},
           {"legal_form", "field.legal_form"},
           {"country", "field.country"},
           {"registered_on", "field.registered_on"},
           {"status", "field.status"}
         ]},
        {"group.taxes",
         [
           {"inn", "field.inn"},
           {"kpp", "field.kpp"},
           {"ogrn", "field.ogrn"},
           {"ogrnip", "field.ogrnip"},
           {"okpo", "field.okpo"},
           {"tax_regime", "field.tax_regime"},
           {"vat", "field.vat"},
           {"vat_rate", "field.vat_rate"}
         ]},
        {"group.addresses",
         [
           {"legal_address", "field.legal_address"},
           {"actual_address", "field.actual_address"},
           {"postal_address", "field.postal_address"}
         ]},
        {"group.responsible",
         @contacts ++ [{"site", "field.site"}, @manager, {"accountant_id", "field.accountant_id"}]}
      ] ++ @bank_groups,
    "offices" => [
      {"group.site",
       [
         {"site_type", "field.site_type"},
         {"status", "field.status"},
         {"entity_ids", "field.extra_entities"}
       ]},
      {"group.location",
       [
         {"country", "field.country"},
         {"city", "field.city"},
         {"address", "field.address"},
         {"latitude", "field.latitude"},
         {"longitude", "field.longitude"}
       ]},
      {"group.hours",
       @contacts ++ [@manager, {"timezone", "field.timezone"}, {"hours", "field.hours"}]}
    ],
    "departments" => [
      {"group.structure",
       [{"parent_id", "field.parent_id"}, @manager, {"deputy_id", "field.deputy_id"}]},
      {"group.links", [{"office_ids", "field.office_ids"}, {"entity_ids", "field.entity_ids"}]},
      {"group.tasks",
       [
         {"phone", "field.phone"},
         {"extension", "field.extension"},
         {"email", "field.department_email"},
         {"responsibilities", "field.responsibilities"}
       ]}
    ]
  }
  @choices %{
    "entity_type" => [{"legal", "field.legal"}, {"ip", "field.ip"}],
    "site_type" => [
      {"office", "field.office"},
      {"branch", "field.branch"},
      {"warehouse", "field.warehouse"},
      {"shop", "field.shop"},
      {"factory", "field.factory"},
      {"representative", "field.representative"}
    ],
    "status" => [{"active", "field.active"}, {"archived", "field.archived"}],
    "vat" => [{"yes", "field.yes"}, {"no", "field.no"}]
  }
  @references %{
    "entities" => ~w(manager_id accountant_id),
    "offices" => ~w(manager_id),
    "departments" => ~w(parent_id manager_id deputy_id)
  }
  @links %{
    "entities" => [],
    "offices" => [{"entity_ids", "office_entities", "entities"}],
    "departments" => [
      {"entity_ids", "department_entities", "entities"},
      {"office_ids", "department_offices", "offices"}
    ]
  }
  @keys Map.new(@groups, fn {kind, groups} ->
          {kind, for({_, fields} <- groups, {key, _} <- fields, do: key)}
        end)

  def groups(kind), do: Map.fetch!(@groups, kind)
  def choices(key), do: @choices[key]
  def references(kind), do: Map.fetch!(@references, kind)
  def links(kind), do: Map.fetch!(@links, kind)

  def label(key) do
    Enum.find_value(@groups, fn {_, groups} ->
      Enum.find_value(groups, fn {_, fields} ->
        if pair = List.keyfind(fields, key, 0), do: elem(pair, 1)
      end)
    end) || "catalog.details"
  end

  def acyclic?(parents, id), do: walk(parents, id, MapSet.new())
  defp walk(_, nil, _), do: true

  defp walk(parents, id, seen) do
    not MapSet.member?(seen, id) and walk(parents, parents[id], MapSet.put(seen, id))
  end

  def metadata(kind, details) do
    Map.drop(details, references(kind) ++ Enum.map(links(kind), &elem(&1, 0)))
  end

  def valid_metadata?(kind, value) do
    is_map(value) and metadata(kind, value) == value and validate(kind, value) == {:ok, value}
  end

  # LiveView adds sibling markers to untouched controls in nested forms.
  def form_params(%{"details" => fields} = params) when is_map(fields) do
    clean =
      Map.reject(fields, fn
        {"_unused_" <> _, _} -> true
        _ -> false
      end)

    Map.put(params, "details", clean)
  end

  def form_params(params), do: params

  # Only retain known, bounded controls, including incomplete text while typing.
  def draft(kind, params) do
    base = Map.take(params, ~w(name entity_id catalog_version))
    fields = Map.get(form_params(params), "details", %{})

    if is_map(fields) and Enum.all?(base, fn {_, v} -> text?(v, 1024) end) and
         Enum.all?(fields, fn {key, v} ->
           key in @keys[kind] and
             if key in ~w(office_ids entity_ids), do: valid_ids?(v), else: text?(v, 1024)
         end) do
      Map.put(base, "details", fields)
    end
  end

  def validate(kind, fields) when is_map(fields) do
    keys = Map.fetch!(@keys, kind)

    if Enum.all?(Map.keys(fields), &(&1 in keys)) do
      Enum.reduce_while(fields, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
        cond do
          key in ~w(office_ids entity_ids) and valid_ids?(value) ->
            {:cont, {:ok, Map.put(acc, key, Enum.reject(value, &(&1 == "")))}}

          key in ~w(office_ids entity_ids) or not text?(value, 256) ->
            {:halt, {:error, key}}

          String.trim(value) == "" ->
            {:cont, {:ok, acc}}

          true ->
            {:cont, {:ok, Map.put(acc, key, String.trim(value))}}
        end
      end)
      |> check()
    else
      {:error, "details"}
    end
  end

  def validate(_, _), do: {:error, "details"}

  defp check({:error, _} = error), do: error

  defp check({:ok, %{"vat" => "no", "vat_rate" => _}}), do: {:error, "vat_rate"}

  defp check({:ok, data} = result) do
    case Enum.find(data, fn {key, value} ->
           not valid?(key, value, data["entity_type"] == "ip")
         end) do
      {key, _} ->
        {:error, key}

      nil ->
        if Map.has_key?(data, "latitude") == Map.has_key?(data, "longitude"),
          do: result,
          else: {:error, if(data["latitude"], do: "longitude", else: "latitude")}
    end
  end

  defp text?(v, n),
    do:
      is_binary(v) and byte_size(v) <= n and String.valid?(v) and
        not Regex.match?(~r/[[:cntrl:]]/u, v)

  defp id?(v), do: is_binary(v) and byte_size(v) <= 18 and Regex.match?(~r/\A[1-9][0-9]*\z/, v)
  # A leading empty checkbox sentinel lets a full browser form clear the last link.
  defp valid_ids?(["" | ids]), do: ids?(ids)
  defp valid_ids?(ids), do: ids?(ids)

  defp ids?(ids),
    do: is_list(ids) and length(ids) <= 64 and Enum.all?(ids, &id?/1) and ids == Enum.uniq(ids)

  defp digits?(v, n), do: byte_size(v) == n and Regex.match?(~r/\A[0-9]+\z/, v)

  defp valid?(key, v, _) when is_map_key(@choices, key), do: List.keymember?(@choices[key], v, 0)

  defp valid?(key, v, _) when key in ~w(phone email site timezone),
    do: Organization.valid_contact?(key, v)

  defp valid?(key, v, _) when key in ~w(manager_id accountant_id parent_id deputy_id), do: id?(v)

  defp valid?("registered_on", v, _),
    do:
      Regex.match?(~r/\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z/, v) and
        match?({:ok, %Date{year: y}} when y > 0, Date.from_iso8601(v))

  defp valid?("vat_rate", v, _),
    do: Regex.match?(~r/\A(?:[0-9]{1,2}(?:[.,][0-9]{1,2})?|100(?:[.,]0{1,2})?)\z/, v)

  defp valid?("inn", v, ip), do: digits?(v, if(ip, do: 12, else: 10))
  defp valid?("kpp", v, ip), do: not ip and Regex.match?(~r/\A[0-9]{4}[A-Z0-9]{2}[0-9]{3}\z/, v)
  defp valid?("ogrn", v, ip), do: not ip and digits?(v, 13)
  defp valid?("ogrnip", v, ip), do: ip and digits?(v, 15)
  defp valid?("okpo", v, ip), do: digits?(v, if(ip, do: 10, else: 8))
  defp valid?("bic_" <> _, v, _), do: digits?(v, 9)
  defp valid?("account_" <> _, v, _), do: digits?(v, 20)
  defp valid?("correspondent_" <> _, v, _), do: digits?(v, 20)
  defp valid?("extension", v, _), do: Regex.match?(~r/\A[0-9]{1,10}\z/, v)
  defp valid?("latitude", v, _), do: coordinate?(v, 90)
  defp valid?("longitude", v, _), do: coordinate?(v, 180)
  defp valid?(_, _, _), do: true

  defp coordinate?(v, limit) do
    Regex.match?(~r/\A-?[0-9]{1,3}(?:\.[0-9]{1,8})?\z/, v) and
      abs(elem(Float.parse(v), 0)) <= limit
  end
end

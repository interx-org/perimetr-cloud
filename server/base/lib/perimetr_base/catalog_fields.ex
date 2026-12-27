defmodule PerimetrBase.CatalogFields do
  @moduledoc false
  use Phoenix.Component
  import PerimetrBase.I18n, only: [t: 1, t: 2]
  alias PerimetrBase.{Catalog, Organization}

  def details(assigns) do
    ~H"""
    <details class="catalog-details" id={"details-#{@kind}-#{@id}"}>
      <summary>{t("catalog.details")} <span>{t("catalog.optional")}</span></summary>
      <p>{t("catalog.privacy")}</p>
      <p :if={@kind == "entities"}>{t("catalog.entities")}</p>
      <p :if={@kind == "offices"}>{t("catalog.offices")}</p>
      <p :if={@kind == "departments"}>{t("catalog.departments")}</p>
      <datalist :if={@kind == "offices"} id="site-zones">
        <option :for={zone <- Organization.zones()} value={zone}>{zone}</option>
      </datalist>
      <fieldset :for={{title,fields} <- Catalog.groups(@kind)}>
        <legend>{group_title(title)}</legend>
        <div class="catalog-grid">
          <.control :for={{key,label} <- fields} field={key} label={t(label)} value={@data[key]}
            options={options(key, @lists, @people, @id)} />
        </div>
      </fieldset>
    </details>
    """
  end

  defp group_title({key, number}), do: t(key, %{"number" => number})
  defp group_title(key), do: t(key)

  defp options(key, lists, people, id) do
    case key do
      "parent_id" ->
        lists["departments"] |> Enum.reject(&(to_string(&1["id"]) == id)) |> names()

      "entity_ids" ->
        names(lists["entities"])

      "office_ids" ->
        names(lists["offices"])

      k when k in ~w(manager_id accountant_id deputy_id) ->
        names(people)

      _ ->
        if choices = Catalog.choices(key) do
          for {id, label} <- choices, do: {id, t(label)}
        end
    end
  end

  defp names(rows) do
    Enum.map(rows, fn row ->
      suffix = if row["active"] == 0, do: " · " <> t("catalog.blocked"), else: ""
      {to_string(row["id"]), row["name"] <> suffix}
    end)
  end

  defp control(%{options: nil} = assigns) do
    ~H"""
    <label>{@label}
      <input name={"details[#{@field}]"} value={@value} maxlength="256"
        type={if @field == "registered_on", do: "date", else: "text"}
        list={if @field == "timezone", do: "site-zones"}
        placeholder={hint(@field)} />
    </label>
    """
  end

  defp control(assigns) do
    assigns = assign(assigns, :multiple, assigns.field in ~w(entity_ids office_ids))

    ~H"""
    <div class="catalog-options" role="group" aria-label={@label}>
      <strong>{@label}</strong>
      <div class="catalog-choices">
        <input :if={@multiple} type="hidden" name={"details[#{@field}][]"} value="" />
        <span :if={@multiple and @options == []}>{t("catalog.no_options")}</span>
        <label :if={!@multiple} class="check">
          <input type="radio" name={"details[#{@field}]"} value="" checked={@value in [nil, ""]} />{t("catalog.unspecified")}
        </label>
        <label :for={{id, title} <- @options} class="check">
          <input type={if @multiple, do: "checkbox", else: "radio"}
            name={"details[#{@field}]" <> if(@multiple, do: "[]", else: "")}
            value={id} checked={if @multiple, do: id in (@value || []), else: id == @value} />
          {title}
        </label>
      </div>
    </div>
    """
  end

  defp hint("site"), do: "https://company.ru"
  defp hint("hours"), do: t("hint.hours")
  defp hint("timezone"), do: "Europe/Moscow"
  defp hint("latitude"), do: t("hint.latitude")
  defp hint("longitude"), do: t("hint.longitude")
  defp hint(_), do: nil
end

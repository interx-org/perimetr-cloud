defmodule PerimetrBase.Words do
  @moduledoc """
  Words that mean nothing to people of clients: they have no Drive and no history. In every
  language that the program speaks, as its own pages for employees write them.
  """
  @words %{
    "ru" => ~w(диск истори),
    "en" => ~w(drive history),
    "tr" => ~w(disk geçmiş),
    "zh" => ~w(磁盘 云盘 历史),
    "fr" => ~w(disque drive historique),
    "de" => ~w(laufwerk verlauf),
    "es" => ~w(disco drive historial),
    "pt" => ~w(disco drive histórico),
    "ar" => ~w(القرص السجل)
  }

  def languages, do: Map.keys(@words)

  @doc "Which of them are in this text."
  def inside(text, language) do
    text = String.downcase(text)
    Enum.filter(Map.fetch!(@words, language), &String.contains?(text, &1))
  end
end

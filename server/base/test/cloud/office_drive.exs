defmodule PerimetrCloud.OfficeDrive do
  @moduledoc """
  A Drive in memory with the rules of `DriveDocs` that the rooms rely on: a grant
  is bound to one version, an upload publishes once, a copy never replaces.
  """
  use Agent

  def start_link(_),
    do:
      Agent.start_link(fn ->
        %{
          files: %{},
          grants: %{},
          uploads: %{},
          receipts: %{},
          copies: [],
          shown: [],
          clients: true,
          made: %{},
          calls: [],
          next: %{},
          n: 0
        }
      end)

  def file(d, id, name, data),
    do: Agent.update(d, &put_in(&1.files[id], %{name: name, version: 1, data: data}))

  @doc "A company that has no clients at all."
  def alone(d), do: Agent.update(d, &%{&1 | clients: false})

  @doc "The file is open to somebody outside from now on."
  def show(d, id), do: Agent.update(d, &%{&1 | shown: [id | &1.shown]})

  @doc "A grant for a person, as the page of the Drive issues it."
  def grant(d, file, user, opts \\ []) do
    Agent.get_and_update(d, fn s ->
      cap = String.pad_trailing("cap-#{s.n + 1}-#{user}-", 43, "x")
      f = s.files[file]

      g = %{
        user: user,
        file: file,
        version: f.version,
        name: f.name,
        edit: Keyword.get(opts, :edit, not old?(f.name)),
        # The right to make a file beside it.
        write: Keyword.get(opts, :write, true),
        external: Keyword.get(opts, :external, false),
        # The number of the client that somebody from outside belongs to.
        client: if(opts[:external], do: Keyword.get(opts, :client, 1)),
        full: Keyword.get(opts, :full, false),
        # The client has used up the space that is left for what is open already.
        over: Keyword.get(opts, :over, false),
        live: true
      }

      {cap, %{put_in(s.grants[cap], g) | n: s.n + 1}}
    end)
  end

  defp old?(name), do: String.downcase(Path.extname(name)) in ~w(.doc .xls .ppt)

  def change(d, cap, fields),
    do: Agent.update(d, &update_in(&1.grants[cap], fn g -> Map.merge(g, Map.new(fields)) end))

  def revoke(d, cap), do: change(d, cap, live: false)

  @doc "Someone replaces the file outside the editor."
  def replace(d, file, data),
    do:
      Agent.update(
        d,
        &update_in(&1.files[file], fn f -> %{f | version: f.version + 1, data: data} end)
      )

  @doc "The next answers of an operation. `:lost` does the work and loses the answer."
  def next(d, op, answers), do: Agent.update(d, &put_in(&1.next[op], List.wrap(answers)))

  def get(d, file), do: Agent.get(d, & &1.files[file])
  def copies(d), do: Agent.get(d, &Enum.reverse(&1.copies))

  def calls(d, op),
    do:
      Agent.get(d, fn s -> for {^op, cap, fields} <- Enum.reverse(s.calls), do: {cap, fields} end)

  def live(d), do: Agent.get(d, fn s -> for {cap, %{live: true}} <- s.grants, do: cap end)

  def call(d, op, cap, fields) do
    Agent.get_and_update(d, fn s ->
      s = %{s | calls: [{op, cap, Map.drop(fields, [:data])} | s.calls]}

      case s.next[op] do
        [:lost | rest] ->
          {_, s} = act(op, s, cap, s.grants[cap], fields)
          {{:error, :unavailable}, put_in(s.next[op], rest)}

        [:ok | rest] ->
          act(op, put_in(s.next[op], rest), cap, s.grants[cap], fields)

        [answer | rest] ->
          {answer, put_in(s.next[op], rest)}

        _ ->
          act(op, s, cap, s.grants[cap], fields)
      end
    end)
  end

  defp act(:release, s, cap, g, _),
    do: {{:ok, %{}}, if(g, do: put_in(s.grants[cap].live, false), else: s)}

  defp act(_, s, _, g, _) when g == nil or not g.live, do: {{:error, :forbidden}, s}
  defp act(:space, s, _, g, _), do: {{:ok, %{over: g.over}}, s}
  defp act(:clients, s, _, _, _), do: {{:ok, %{any: s.clients}}, s}

  # Nobody here has left for good.
  defp act(:left, s, _, _, _), do: {{:error, :forbidden}, s}

  defp act(op, s, cap, g, fields)
       when op in [:outcome, :restart_begin, :recovery_begin, :recovery_chunk, :recovery_finish],
       do: later(op, s, cap, g, fields)

  defp act(op, s, cap, g, fields) do
    f = s.files[g.file]

    cond do
      f.version != g.version ->
        {{:error, :conflict}, s}

      op in [:opened, :begin, :chunk, :finish, :abandon] and not g.edit ->
        {{:error, :forbidden}, s}

      fields[:peer] && not match?(%{live: true, edit: true}, s.grants[fields.peer]) ->
        {{:error, :forbidden}, s}

      true ->
        now(op, s, cap, g, f, fields)
    end
  end

  defp now(:info, s, cap, %{full: true} = g, f, fields) do
    {{:ok, info}, s} = now(:info, s, cap, %{g | full: false, edit: false}, f, fields)
    {{:ok, Map.put(info, :why, {"docs.client_full", %{}})}, s}
  end

  defp now(op, s, _, g, f, _) when op in [:info, :check],
    do:
      {{:ok,
        %{
          id: g.file,
          version: f.version,
          name: f.name,
          user: g.user,
          label: "Имя " <> g.user <> if(g.external, do: " (Ромашка)", else: ""),
          own: "Имя " <> g.user,
          role: if(g.external, do: "Клиент", else: "Сотрудник"),
          external: g.external,
          client: g.client,
          shown: g.external or g.file in s.shown,
          edit: g.edit,
          lang: "ru",
          size: byte_size(f.data)
        }}, s}

  defp now(:opened, s, _, _, f, _), do: {{:ok, %{version: f.version}}, s}

  defp now(:read, s, _, _, f, %{offset: at}),
    do: {{:ok, %{data: binary_part(f.data, at, min(1_048_576, byte_size(f.data) - at))}}, s}

  defp now(:begin, s, _, g, f, %{expected: v, total: total}) when v == f.version,
    do:
      upload(s, %{
        kind: :version,
        file: g.file,
        version: v,
        total: total,
        data: "",
        state: :staged
      })

  defp now(:chunk, s, _, _, _, fields), do: chunk(s, fields)

  defp now(:abandon, s, _, _, _, %{upload: u}),
    do: {{:ok, %{}}, put_in(s.uploads[u].state, :gone)}

  defp now(:finish, s, _, g, f, %{upload: u, expected: v, total: total}) do
    case s.uploads[u] do
      %{state: :staged, version: ^v, total: ^total, data: data}
      when v == f.version and byte_size(data) == total ->
        grants =
          Map.new(s.grants, fn {c, x} ->
            {c, if(x.file == g.file and x.version == v, do: %{x | version: v + 1}, else: x)}
          end)

        s = put_in(s.uploads[u].state, :committed)

        {{:ok, %{version: v + 1}},
         put_in(%{s | grants: grants}.files[g.file], %{f | version: v + 1, data: data})}

      _ ->
        {{:error, :conflict}, s}
    end
  end

  # Beside a file of an old format, once for each version.
  defp now(:converted, s, _, g, f, _) do
    id = s.made[{g.file, f.version}]
    copy = if id, do: %{id: id, name: s.files[id].name}
    {{:ok, %{write: g.write, copy: copy}}, s}
  end

  defp now(:convert, s, cap, g, f, %{data: data}) do
    case now(:converted, s, cap, g, f, %{}) do
      {{:ok, %{write: false}}, s} ->
        {{:error, :forbidden}, s}

      {{:ok, %{copy: nil}}, s} ->
        {id, ext} = {"new-#{map_size(s.made) + 1}", String.downcase(Path.extname(f.name)) <> "x"}
        file = %{name: Path.rootname(f.name) <> ext, version: 1, data: data}
        s = %{put_in(s.files[id], file) | made: Map.put(s.made, {g.file, f.version}, id)}
        {{:ok, %{id: id, name: file.name, made: true}}, s}

      {{:ok, %{copy: copy}}, s} ->
        {{:ok, Map.put(copy, :made, false)}, s}
    end
  end

  defp now(:follow, s, _, g, f, _) do
    id = s.made[{g.file, f.version}]
    cap = String.pad_trailing("cap-#{s.n + 1}-#{g.user}-", 43, "x")
    new = %{g | file: id, version: s.files[id].version, name: s.files[id].name, edit: true}
    {{:ok, %{cap: cap}}, %{put_in(s.grants[cap], new) | n: s.n + 1}}
  end

  defp now(_, s, _, _, _, _), do: {{:error, :conflict}, s}

  defp later(:outcome, s, _, _, %{upload: u, expected: v}) do
    case s.uploads[u] do
      %{state: :committed, version: ^v} -> {{:ok, %{state: :committed, version: v + 1}}, s}
      %{state: :staged} -> {{:ok, %{state: :staged}}, s}
      _ -> {{:error, :conflict}, s}
    end
  end

  defp later(op, s, _, g, %{request_id: id, expected: v, total: total} = fields)
       when op in [:restart_begin, :recovery_begin] do
    original = s.uploads[fields[:original_upload]]
    key = {id, v}

    cond do
      not g.edit ->
        {{:error, :forbidden}, s}

      op == :restart_begin and match?(%{state: :committed}, original) ->
        {{:ok, %{state: :committed, version: v + 1}}, s}

      s.receipts[key] ->
        {{:ok, s.receipts[key]}, s}

      true ->
        s = if original, do: put_in(s.uploads[fields.original_upload].state, :gone), else: s

        upload(s, %{
          kind: :copy,
          key: key,
          file: g.file,
          version: v,
          total: total,
          data: "",
          state: :staged,
          peer: fields[:peer],
          user: g.user
        })
    end
  end

  defp later(:recovery_chunk, s, _, _, fields), do: chunk(s, fields)

  defp later(:recovery_finish, s, _, _, %{upload: u, total: total}) do
    case s.uploads[u] do
      %{kind: :copy, state: :staged, total: ^total, data: data} = up
      when byte_size(data) == total ->
        reply = %{version: 1, id: "copy-" <> u, name: "copy.docx"}
        s = put_in(s.uploads[u].state, :committed)

        {{:ok, reply},
         %{
           s
           | receipts: Map.put(s.receipts, up.key, reply),
             copies: [Map.take(up, [:data, :user, :peer, :version]) | s.copies]
         }}

      _ ->
        {{:error, :conflict}, s}
    end
  end

  defp later(_, s, _, _, _), do: {{:error, :conflict}, s}

  defp upload(s, up) do
    id = "u#{s.n + 1}"
    {{:ok, %{upload: id}}, %{put_in(s.uploads[id], up) | n: s.n + 1}}
  end

  defp chunk(s, %{upload: u, offset: at, data: data}) do
    case s.uploads[u] do
      %{state: :staged, data: have} when byte_size(have) == at ->
        {{:ok, %{offset: at + byte_size(data)}}, put_in(s.uploads[u].data, have <> data)}

      _ ->
        {{:error, :conflict}, s}
    end
  end
end

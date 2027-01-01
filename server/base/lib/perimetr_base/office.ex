defmodule PerimetrBase.Office do
  @moduledoc false
  alias PerimetrBase.{
    Accounts,
    CatalogStore,
    Clients,
    Computers,
    DB,
    Drive,
    Input,
    Organization,
    Password,
    PersonnelStore,
    PositionStore,
    Structure,
    StructureStore
  }

  @tables %{"entities" => "entity", "offices" => "office", "departments" => "department"}
  @profile "id,name,login,job_title,email,work_phone,mobile,role,active,department_id,work_visible,mobile_visible"

  def directory(conn, user, params) do
    query = Input.field(conn, params, "q", false)
    search = String.downcase(query)
    id = user["id"]

    {scope, args} =
      case user["role"] do
        role when role in ["owner", "manager"] ->
          {"", []}

        "employee" ->
          {" AND (u.id = $1 OR u.id IN (SELECT user_id FROM memberships WHERE office_id IN
            (SELECT office_id FROM memberships WHERE user_id = $1)))", [id]}
      end

    offices =
      DB.rows(conn, """
      SELECT m.user_id, o.name FROM memberships m JOIN offices o ON m.office_id = o.id
      ORDER BY o.name
      """)
      |> Enum.group_by(& &1["user_id"], & &1["name"])

    people =
      DB.rows(
        conn,
        """
        SELECT u.id, u.name, u.job_title, u.email, u.work_phone, u.mobile,
               u.work_visible, u.mobile_visible, d.name AS department
        FROM users u LEFT JOIN departments d ON d.id = u.department_id
        WHERE u.active = 1 #{scope} ORDER BY u.name,u.id
        """,
        args
      )
      |> Enum.map(fn row ->
        private = user["role"] == "owner" or row["id"] == id

        %{
          name: row["name"],
          job: row["job_title"],
          email: row["email"],
          department: row["department"],
          offices: Enum.join(Map.get(offices, row["id"], []), ", "),
          work: if(private or row["work_visible"] == 1, do: row["work_phone"]),
          mobile: if(private or row["mobile_visible"] == 1, do: row["mobile"])
        }
      end)
      |> Enum.filter(fn person ->
        person |> Map.values() |> Enum.join(" ") |> String.downcase() |> String.contains?(search)
      end)

    %{people: people, query: query}
  end

  def lists(conn) do
    catalog = DB.catalog_schema!(conn)

    lists =
      Map.new(~w(entities offices), fn table ->
        rows =
          DB.rows(conn, """
          SELECT t.id,t.name,d.metadata->>'status' AS status
          FROM #{table} t JOIN #{catalog}.#{table} d ON d.id=t.id ORDER BY t.name
          """)

        {table, rows}
      end)

    Map.put(lists, "departments", DB.rows(conn, "SELECT * FROM departments ORDER BY name"))
  end

  def management(conn) do
    staff =
      DB.rows(conn, """
      SELECT id,name,login,role,active,department_id,job_title
      FROM users WHERE id <> 1 ORDER BY name,id
      """)

    %{
      staff: staff,
      lists: Map.put(CatalogStore.lists(conn), "positions", PositionStore.list(conn))
    }
  end

  def new_editor(conn, raw) do
    department = Input.reference(conn, "departments", raw)

    editor_data(conn, %{"department_id" => department, "structure" => Structure.empty()}, [])
  end

  def editor(conn, raw) do
    staff = find!(conn, raw)
    ids = office_ids(conn, staff["id"])
    link = PositionStore.staff!(conn, staff["id"])

    staff =
      Map.merge(staff, %{
        "details" => PersonnelStore.read!(conn, staff["id"]),
        "structure" => StructureStore.read!(conn, staff["id"]),
        "staff_version" => to_string(link["version"]),
        "position_id" => if(link["position_id"], do: "keep", else: "")
      })

    editor_data(conn, staff, ids)
  end

  defp editor_data(conn, staff, ids) do
    supervisors =
      DB.rows(
        conn,
        """
        SELECT id,name,active FROM users
        WHERE id<>$1 AND (active=1 OR id::text=$2) ORDER BY name,id
        """,
        [staff["id"] || 0, staff["structure"]["supervisor_id"]]
      )

    %{
      staff: staff,
      memberships: ids,
      supervisors: supervisors,
      lists: lists(conn),
      positions: active_positions(conn)
    }
  end

  defp office_ids(conn, id) do
    DB.rows(conn, "SELECT office_id FROM memberships WHERE user_id = $1 ORDER BY office_id", [id])
    |> Enum.map(& &1["office_id"])
  end

  defp active_positions(conn) do
    PositionStore.list(conn) |> Enum.filter(&(&1["details"]["status"] == "active"))
  end

  defp find!(conn, raw) do
    id = Input.id(conn, raw)

    DB.one(conn, "SELECT #{@profile} FROM users WHERE id = $1 AND role <> 'owner'", [id]) ||
      DB.reject(conn)
  end

  def organization(conn) do
    schema = DB.organization_schema!(conn)

    row =
      DB.one(conn, """
      SELECT s.organization, p.metadata, p.version, u.name AS owner, u.login
      FROM settings s JOIN #{schema}.profile p ON p.id = s.id
      JOIN users u ON u.id = 1 AND u.role = 'owner'
      WHERE s.id = 1
      """)

    fields =
      Map.merge(row["metadata"], %{
        "name" => row["organization"],
        "version" => to_string(row["version"])
      })

    %{org: fields, owner: row["owner"], owner_login: row["login"]}
  end

  def save(conn, ["organization"], params) do
    case Organization.validate(params) do
      {:ok, name, version, metadata} ->
        schema = DB.organization_schema!(conn)

        count =
          DB.run(
            conn,
            """
            UPDATE #{schema}.profile SET metadata = $1, version = version + 1
            WHERE id = 1 AND version = $2
            """,
            [metadata, version]
          )

        if count != 1, do: DB.reject(conn, :stale)
        1 = DB.run(conn, "UPDATE settings SET organization = $1 WHERE id = 1", [name])
        record(conn, "organization.profile.update", 1, "/manage?catalog=organization")

      {:error, field} ->
        DB.reject(conn, {:organization, field})
    end
  end

  def save(conn, [table, raw, "delete"], params) when is_map_key(@tables, table) do
    id = Input.id(conn, raw)
    unless params["confirm"] == "yes", do: DB.reject(conn)
    row = CatalogStore.current!(conn, table, id)
    CatalogStore.verify!(conn, row, params, :delete)

    {sql, reason} =
      case table do
        "entities" -> {"SELECT 1 FROM offices WHERE entity_id = $1 LIMIT 1", :has_offices}
        "offices" -> {"SELECT 1 FROM memberships WHERE office_id = $1 LIMIT 1", :has_members}
        "departments" -> {"SELECT 1 FROM users WHERE department_id = $1 LIMIT 1", :has_staff}
      end

    if DB.one(conn, sql, [id]), do: DB.reject(conn, reason)
    if table == "offices" and Clients.in_office?(conn, id), do: DB.reject(conn, :has_clients)
    StructureStore.protect!(conn, table, id)
    CatalogStore.remove!(conn, table, id)
    1 = DB.run(conn, "DELETE FROM #{table} WHERE id = $1", [id])
    DB.audit(conn, 1, @tables[table] <> ".delete", id)
    {:deleted, table, id}
  end

  def save(conn, [table | rest], params) when is_map_key(@tables, table) do
    name = Input.field(conn, params, "name")

    id =
      case rest do
        [] -> nil
        [raw] -> Input.id(conn, raw)
        _ -> DB.reject(conn, :missing)
      end

    old = if id, do: CatalogStore.current!(conn, table, id)

    primary =
      if table == "offices" do
        if Map.has_key?(params, "entity_id"),
          do: Input.reference(conn, "entities", params["entity_id"]),
          else: old["entity_id"]
      end

    details = CatalogStore.prepare!(conn, table, old, params, primary)

    fields =
      if table == "offices", do: [{"name", name}, {"entity_id", primary}], else: [{"name", name}]

    if DB.one(conn, "SELECT id FROM #{table} WHERE name = $1 AND id <> $2", [name, id || 0]),
      do: DB.reject(conn)

    target = persist(conn, table, id, fields)
    CatalogStore.write!(conn, table, target, old, details)
    record(conn, @tables[table] <> operation(id), target, "/manage?catalog=#{table}")
  end

  def save(conn, ["positions" | rest], params), do: PositionStore.save(conn, rest, params)

  def save(conn, ["employees"], params), do: profile(conn, nil, params)
  def save(conn, ["employees", raw], params), do: profile(conn, find!(conn, raw), params)

  def save(conn, ["employees", raw, "password"], params) do
    id = find!(conn, raw)["id"]
    PositionStore.access_change!(conn, id, params)
    Accounts.change_hash(conn, id, Input.password(conn, params))
    record(conn, "employee.reset", id, "/employees/#{id}")
  end

  def save(conn, ["employees", raw, "status"], params) do
    id = find!(conn, raw)["id"]
    PositionStore.access_change!(conn, id, params)
    unless params["active"] in ["0", "1"], do: DB.reject(conn)
    active = String.to_integer(params["active"])

    if active == 1 and
         DB.one(conn, "SELECT id FROM users WHERE id = $1 AND password_hash IS NULL", [id]),
       do: DB.reject(conn, :reset)

    if active == 0,
      do: Drive.remove!(conn, id, office_ids(conn, id)),
      else: Drive.welcome!(conn, id)

    1 = DB.run(conn, "UPDATE users SET active = $1 WHERE id = $2", [active, id])
    Accounts.revoke(conn, id)
    Computers.revoke_all(conn, id)

    record(
      conn,
      if(active == 1, do: "employee.enable", else: "employee.block"),
      id,
      "/employees/#{id}"
    )
  end

  def save(conn, _, _), do: DB.reject(conn, :missing)

  @staff_fields ~w(name login role job_title department_id email work_phone mobile work_visible mobile_visible
                   offices_present visibility_present password position_id staff_id staff_version _csrf_token)
  defp profile(conn, staff, p) do
    unless Enum.all?(p, fn
             {key, _} when key in ["details", "structure"] ->
               true

             {key, values} when key in ["office_ids", "position_ack"] ->
               is_list(values) and Enum.all?(values, &is_binary/1)

             {key, value} ->
               key in @staff_fields and is_binary(value)
           end),
           do: DB.reject(conn)

    id = staff["id"]
    # A position-aware client can omit the membership controls. The full
    # browser form marks the office group so unchecking every box still works.
    position_edit =
      id != nil and (Map.has_key?(p, "position_id") or Map.has_key?(p, "staff_version"))

    replace_offices =
      not position_edit or Map.has_key?(p, "office_ids") or p["offices_present"] == "1"

    p =
      if position_edit do
        p
        |> Map.put_new("department_id", to_string(staff["department_id"]))
        |> Map.put_new("job_title", staff["job_title"])
      else
        p
      end

    assignment = PositionStore.assignment!(conn, id, p)
    private_edit = id != nil and (Map.has_key?(p, "details") or Map.has_key?(p, "structure"))
    details = PersonnelStore.prepare!(conn, id, Map.get(p, "details", %{}))

    p = if private_edit, do: preserve_contacts(staff, p), else: p
    login = Input.login(conn, p)

    if DB.one(conn, "SELECT id FROM users WHERE login = $1 AND id <> $2", [login, id || 0]),
      do: DB.reject(conn)

    unless p["role"] in ["employee", "manager"], do: DB.reject(conn)
    ids = Map.get(p, "office_ids", [])
    ids = Enum.map(ids, &Input.reference(conn, "offices", &1)) |> Enum.uniq()
    if nil in ids, do: DB.reject(conn)
    department = Input.reference(conn, "departments", p["department_id"])
    previous = if id, do: office_ids(conn, id), else: []
    memberships = if replace_offices, do: ids, else: previous

    links =
      StructureStore.prepare!(conn, id, Map.get(p, "structure", %{}), memberships, department)

    fields = [
      {"name", Input.field(conn, p, "name")},
      {"login", login},
      {"role", p["role"]},
      {"department_id", department},
      {"job_title", assignment.title},
      {"email", Input.field(conn, p, "email", false)},
      {"work_phone", Input.field(conn, p, "work_phone", false)},
      {"mobile", Input.field(conn, p, "mobile", false)},
      {"work_visible", flag(p["work_visible"])},
      {"mobile_visible", flag(p["mobile_visible"])}
    ]

    fields =
      if id,
        do: fields,
        else:
          fields ++
            [
              {"active", 1},
              {"password_hash", Password.hash(Input.password(conn, p))}
            ]

    private_only =
      private_edit and is_nil(assignment.event) and
        Enum.all?(fields, fn {key, value} -> staff[key] == value end) and
        (not replace_offices or Enum.sort(ids) == previous)

    # The settings lock covers both reads, including structure-only edits.
    old_office = if id, do: Drive.effective_office_id(conn, id)

    target = if private_only, do: id, else: persist(conn, "users", id, fields)
    PositionStore.write_assignment!(conn, target, assignment)

    if is_nil(id) or Map.has_key?(p, "details"),
      do: PersonnelStore.write!(conn, target, details, is_nil(id))

    if replace_offices and not private_only do
      DB.run(conn, "DELETE FROM memberships WHERE user_id = $1", [target])

      for office <- ids do
        DB.run(conn, "INSERT INTO memberships (user_id,office_id) VALUES ($1,$2)", [
          target,
          office
        ])
      end
    end

    if links, do: StructureStore.write!(conn, target, links, is_nil(id))

    if id do
      new_office = Drive.effective_office_id(conn, id)
      removed = if p["role"] == "employee", do: previous -- memberships, else: previous

      revoked =
        if old_office && old_office != new_office,
          do: Enum.uniq([old_office | removed]),
          else: removed

      Drive.remove!(conn, id, revoked)
      if staff["active"] == 1 and p["role"] == "employee", do: Drive.welcome!(conn, id)
      # Lost rights end the computers too, and returning them brings none back. An
      # ordinary edit of the card does not ask anybody for the password again.
      if revoked != [] or p["role"] != staff["role"], do: Computers.revoke_all(conn, id)
    end

    unless private_only, do: Accounts.revoke(conn, target)
    record(conn, "employee" <> operation(id), target, "/employees/#{target}")
  end

  # Only the full form signals that an unchecked box means "clear".
  defp preserve_contacts(staff, params) do
    defaults = Map.take(staff, ~w(email work_phone mobile))

    flags =
      if params["visibility_present"] == "1" do
        %{}
      else
        for key <- ~w(work_visible mobile_visible), into: %{}, do: {key, to_string(staff[key])}
      end

    defaults |> Map.merge(flags) |> Map.merge(params)
  end

  # Only the fixed table and column lists above contribute SQL identifiers.
  defp persist(conn, table, id, fields) do
    {columns, params} = Enum.unzip(fields)

    placeholders = Enum.map(1..length(columns), &"$#{&1}")

    {sql, values} =
      if id do
        updates = Enum.zip_with(columns, placeholders, &"#{&1} = #{&2}") |> Enum.join(",")
        {"UPDATE #{table} SET #{updates} WHERE id = $#{length(columns) + 1}", params ++ [id]}
      else
        names = Enum.join(columns, ",")
        {"INSERT INTO #{table} (#{names}) VALUES (#{Enum.join(placeholders, ",")})", params}
      end

    case DB.one(conn, sql <> " RETURNING id", values) do
      %{"id" => target} -> target
      nil -> DB.reject(conn)
    end
  end

  defp flag("1"), do: 1
  defp flag(_), do: 0
  defp operation(nil), do: ".create"
  defp operation(_), do: ".update"

  defp record(conn, event, target, location) do
    DB.audit(conn, 1, event, target)
    {:saved, location, target}
  end
end

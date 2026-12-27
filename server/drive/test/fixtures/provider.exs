%{
  interface: "perimetr.base.drive/0.1.0-qa.1",
  sessions: %{
    "qa-one" => %{account_id: "owner", workspace_id: "space", active: true, member: true},
    "qa-two" => %{
      account_id: "reader",
      workspace_id: "space",
      active: true,
      member: true,
      role: :admin
    },
    "qa-three" => %{account_id: "editor", workspace_id: "space", active: true, member: true},
    "qa-away" => %{account_id: "owner", workspace_id: "other", active: true, member: true},
    "qa-off" => %{account_id: "inactive", workspace_id: "space", active: false, member: true},
    "qa-left" => %{account_id: "former", workspace_id: "space", active: true, member: false}
  }
}

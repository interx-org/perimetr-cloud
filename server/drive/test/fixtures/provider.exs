%{
  interface: "perimetr.base.drive/0.2.0-qa.1",
  sessions: %{
    "qa-one" => %{
      account_id: "owner",
      workspace_id: "space",
      active: true,
      member: true,
      external: false
    },
    "qa-two" => %{
      account_id: "reader",
      workspace_id: "space",
      active: true,
      member: true,
      external: false,
      role: :admin
    },
    "qa-three" => %{
      account_id: "editor",
      workspace_id: "space",
      active: true,
      member: true,
      external: false
    },
    "qa-away" => %{
      account_id: "owner",
      workspace_id: "other",
      active: true,
      member: true,
      external: false
    },
    "qa-off" => %{
      account_id: "inactive",
      workspace_id: "space",
      active: false,
      member: true,
      external: false
    },
    "qa-left" => %{
      account_id: "former",
      workspace_id: "space",
      active: true,
      member: false,
      external: false
    },
    "qa-books" => %{
      account_id: "bookkeeper",
      workspace_id: "space",
      active: true,
      member: true,
      external: true
    },
    "qa-goods" => %{
      account_id: "logistician",
      workspace_id: "space",
      active: true,
      member: true,
      external: true
    },
    "qa-other" => %{
      account_id: "stranger",
      workspace_id: "space",
      active: true,
      member: true,
      external: true
    },
    "qa-unclear" => %{account_id: "unclear", workspace_id: "space", active: true, member: true}
  }
}

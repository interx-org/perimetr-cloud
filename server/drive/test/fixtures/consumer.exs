%{
  required_interface: "perimetr.base.drive/0.1.0-qa.1",
  actor: {"qa-one", "space", "owner"},
  recipient: {"space", "reader"},
  denied_sessions: ["owner", "qa-off", "qa-left", "invalid"],
  denied_recipients: ["inactive", "former", "unknown"]
}

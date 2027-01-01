%{
  required_interface: "perimetr.base.drive/0.2.0-qa.1",
  actor: {"qa-one", "space", "owner"},
  recipient: {"space", "reader"},
  guest: {"qa-books", "space", "bookkeeper"},
  denied_sessions: ["owner", "qa-off", "qa-left", "qa-unclear", "invalid"],
  denied_recipients: ["inactive", "former", "unknown", "unclear", "bookkeeper"]
}

@doc = """
  `Pid.Any` — the phantom "no contract" marker that a BARE `Pid` carries
  as its message-type parameter (`pub struct Pid(message_type =
  Pid.Any)`). Never constructed and never sent: it exists only so the
  untyped handle is a distinct, nameable instantiation the send
  overloads can key on. See `Pid` for the handle model.
  """

pub struct Pid.Any {}

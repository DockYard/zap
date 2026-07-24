@doc = """
  The typed out-of-band event a server's `signal/2` callback receives —
  the honest, source-split replacement for a grab-bag info callback.
  Exhaustively matchable: a monitor fired (`Down`), a trapped exit
  arrived (`Exit`), or a `Server.remind_in` timer came due
  (`Reminder`).
  """

pub union Server.Signal {
  Down :: Process.DownSignal
  Exit :: Process.ExitSignal
  Reminder :: Atom
}

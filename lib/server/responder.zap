@doc = """
  The reified reply capability a `respond/3` callback receives — the
  typed, first-class `from`. Complete it now by returning
  `{:reply, value, state}`, or hold it (return `{:accepted, state}`,
  HTTP-202 style) and complete it later — from ANY process — with
  `Server.respond(responder, value)`. A responder that is never
  completed leaves the caller to its `request` timeout.

  `reply_type` is a phantom: the capability carries the caller's
  address and the request's correlation ref; the type parameter pins
  what the eventual reply must be.
  """

pub struct Server.Responder(reply_type) {
  reply_to :: Pid
  reply_ref :: Process.Ref
}

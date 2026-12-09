extends RefCounted

## Default values used by [code]Courier.ClientOptions[/code] and
## [code]Courier.ServerOptions[/code]. They are constants on purpose: users can
## copy a value into their own options object without touching global state.

const Protocol = preload("res://addons/courier/core/protocol.gd")

const HOST := "127.0.0.1"
const SERVER_HOST := "0.0.0.0"
const PORT := 9000
const MAX_CLIENTS := 8
const MAX_PENDING := 256
const HANDSHAKE_TIMEOUT_MS := 5000
const POLL_BUDGET_MS := 2.0
const MAX_PACKET_SIZE := Protocol.MAX_PACKET_SIZE

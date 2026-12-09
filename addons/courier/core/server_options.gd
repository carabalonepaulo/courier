extends RefCounted

## Configuration for [code]Courier.Server[/code]. Mutate a fresh instance before
## passing it to the server constructor; all properties start at the values in
## [code]Courier.Defaults[/code].

const Defaults = preload("res://addons/courier/core/defaults.gd")

## Address to bind.
var host := Defaults.SERVER_HOST
## Port to bind.
var port := Defaults.PORT
## Maximum simultaneous transport connections.
var max_clients := Defaults.MAX_CLIENTS
## Maximum concurrent invokes the server may have pending per client.
var max_pending_outgoing := Defaults.MAX_PENDING
## Maximum concurrent invokes a client may have pending on this server.
var max_pending_incoming := Defaults.MAX_PENDING
## Kick clients that do not complete the handshake in time. 0 disables it.
var handshake_timeout_ms := Defaults.HANDSHAKE_TIMEOUT_MS
## Maximum time spent processing packets per poll. 0 disables the budget.
## A single handler is not preempted; remaining packets are deferred.
var poll_budget_ms := Defaults.POLL_BUDGET_MS
## Reject packets larger than this before deserializing them.
var max_packet_size := Defaults.MAX_PACKET_SIZE

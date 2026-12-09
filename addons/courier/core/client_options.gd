extends RefCounted

## Configuration for [code]Courier.Client[/code]. Mutate a fresh instance before
## passing it to the client constructor; all properties start at the values in
## [code]Courier.Defaults[/code].

const Defaults = preload("res://addons/courier/core/defaults.gd")

## Address passed to the transport.
var host := Defaults.HOST
## Port passed to the transport.
var port := Defaults.PORT
## Maximum number of concurrent outgoing invokes. 0 means unlimited.
var max_pending_invokes := Defaults.MAX_PENDING
## Abort the connection when the server does not complete the handshake in time.
## 0 disables the timeout.
var handshake_timeout_ms := Defaults.HANDSHAKE_TIMEOUT_MS
## Maximum time spent processing packets per poll. 0 disables the budget.
## A single handler is not preempted; remaining packets are deferred.
var poll_budget_ms := Defaults.POLL_BUDGET_MS
## Reject packets larger than this before decoding them.
var max_packet_size := Defaults.MAX_PACKET_SIZE

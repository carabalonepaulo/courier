class_name Courier
extends RefCounted

## Courier: scene-tree-free, transport-agnostic RPC for Godot 4.
##
## Public entry point. The only global class name is [code]Courier[/code]; every
## other script lives under [code]addons/courier[/code] and is exposed here as a
## constant.
##
## [codeblock]
## var client := Courier.Client.new(Courier.EnetTransportClient.new())
## client.connected.connect(func(): print(await client.invoke(&"game.ping")))
## client.start()
## [/codeblock]
##
## Courier does not provide encryption or authentication. For untrusted
## networks use [code]Courier.WebSocketTransportClient.new(true)[/code] with TLS and
## add authentication on top of the handshake.

const VERSION := "1.0.0"

const Protocol = preload("res://addons/courier/core/protocol.gd")
const Defaults = preload("res://addons/courier/core/defaults.gd")

## Wire protocol version negotiated during the handshake.
const PROTOCOL_VERSION = Protocol.PROTOCOL_VERSION

## Error codes carried by ERROR packets and by the peer error signal.
const ErrorCode = Protocol.ErrorCode

const ClientOptions = preload("res://addons/courier/core/client_options.gd")
const ServerOptions = preload("res://addons/courier/core/server_options.gd")

## RPC client class.
const Client = preload("res://addons/courier/core/client.gd")
## RPC server class.
const Server = preload("res://addons/courier/core/server.gd")

## Base class for custom client transports.
const TransportClient = preload("res://addons/courier/transport/transport_client.gd")
## Base class for custom server transports.
const TransportServer = preload("res://addons/courier/transport/transport_server.gd")

## ENet (UDP, reliable ordered) client transport.
const EnetTransportClient = preload("res://addons/courier/transport/enet_client.gd")
## ENet (UDP, reliable ordered) server transport.
const EnetTransportServer = preload("res://addons/courier/transport/enet_server.gd")

## WebSocket (TCP) client transport.
const WebSocketTransportClient = preload("res://addons/courier/transport/websocket_client.gd")
## WebSocket (TCP) server transport. Supports TLS via constructor arguments.
const WebSocketTransportServer = preload("res://addons/courier/transport/websocket_server.gd")

## Raw TCP client transport. Constructor: (secure := false, tls_client_options).
const TcpTransportClient = preload("res://addons/courier/transport/tcp_client.gd")
## Raw TCP server transport. Constructor: (secure := false, certificate, private_key).
const TcpTransportServer = preload("res://addons/courier/transport/tcp_server.gd")


## Human-readable name for an [enum ErrorCode] value.
static func error_name(code: int) -> String:
	return Protocol.error_name(code)

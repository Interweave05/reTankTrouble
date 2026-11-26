extends Node

signal rooms_changed(addresses: Array[String])

const DISCOVERY_PORT := 27043
const QUERY_INTERVAL_MS := 1200
const ROOM_TIMEOUT_MS := 4000
const PACKETS_PER_FRAME := 32

var _query := "reTankTrouble/lan/1?".to_ascii_buffer()
var _reply := "reTankTrouble/lan/1!".to_ascii_buffer()
var _socket := PacketPeerUDP.new()
var _advertising := false
var _next_query := 0
var _last_seen: Dictionary[String, int] = {}


func _ready() -> void:
	set_process(false)


func advertise_room() -> Error:
	return _listen(DISCOVERY_PORT, true)


func search_rooms() -> Error:
	return _listen(0, false)


func stop() -> void:
	set_process(false)
	_socket.close()
	_last_seen.clear()


func _listen(port: int, advertising: bool) -> Error:
	stop()
	var error := _socket.bind(port, "0.0.0.0")
	if error != OK:
		return error
	_advertising = advertising
	_next_query = 0
	_socket.set_broadcast_enabled(not advertising)
	set_process(true)
	return OK


func _process(_delta: float) -> void:
	if _advertising:
		_reply_to_queries()
	else:
		_search()


func _reply_to_queries() -> void:
	for _index in range(mini(_socket.get_available_packet_count(), PACKETS_PER_FRAME)):
		if _socket.get_packet() != _query:
			continue
		if _socket.set_dest_address(_socket.get_packet_ip(), _socket.get_packet_port()) == OK:
			_socket.put_packet(_reply)


func _search() -> void:
	var now := Time.get_ticks_msec()
	if now >= _next_query:
		_next_query = now + QUERY_INTERVAL_MS
		if _socket.set_dest_address("255.255.255.255", DISCOVERY_PORT) == OK:
			_socket.put_packet(_query)

	var changed := false
	for _index in range(mini(_socket.get_available_packet_count(), PACKETS_PER_FRAME)):
		if _socket.get_packet() != _reply or _socket.get_packet_port() != DISCOVERY_PORT:
			continue
		var address := _socket.get_packet_ip()
		if not _last_seen.has(address):
			changed = true
		_last_seen[address] = now

	for address in _last_seen.keys():
		if now - _last_seen[address] >= ROOM_TIMEOUT_MS:
			_last_seen.erase(address)
			changed = true
	if changed:
		var addresses: Array[String] = []
		addresses.assign(_last_seen.keys())
		addresses.sort()
		rooms_changed.emit(addresses)

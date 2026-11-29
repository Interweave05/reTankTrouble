extends Node

signal rooms_changed(addresses: Array[String])

const DISCOVERY_PORT := 27043
const BROADCAST_ADDRESS := "255.255.255.255"
const MULTICAST_ADDRESS := "239.255.43.43"
const QUERY_INTERVAL_MS := 1200
const ROOM_TIMEOUT_MS := 4000
const PACKETS_PER_FRAME := 32

var _query := "reTankTrouble/lan/2?".to_ascii_buffer()
var _reply := "reTankTrouble/lan/2!".to_ascii_buffer()
var _socket := PacketPeerUDP.new()
var _advertising := false
var _next_query := 0
var _joined_multicast_interfaces: Array[String] = []
var _last_seen: Dictionary[String, int] = {}


func _ready() -> void:
	set_process(false)


func advertise_room() -> Error:
	return _listen(DISCOVERY_PORT, true)


func search_rooms() -> Error:
	return _listen(0, false)


func stop() -> void:
	set_process(false)
	if _socket.is_bound():
		for interface_name in _joined_multicast_interfaces:
			_socket.leave_multicast_group(MULTICAST_ADDRESS, interface_name)
	_joined_multicast_interfaces.clear()
	_socket.close()
	_advertising = false
	_last_seen.clear()


func _listen(port: int, advertising: bool) -> Error:
	stop()
	var error := _socket.bind(port, "0.0.0.0")
	if error != OK:
		return error
	_advertising = advertising
	_next_query = 0
	_socket.set_broadcast_enabled(true)
	if advertising:
		_join_multicast_interfaces()
	set_process(true)
	return OK


func _join_multicast_interfaces() -> void:
	for interface_data in IP.get_local_interfaces():
		var interface_name := str(interface_data.get("name", ""))
		if interface_name.is_empty():
			continue
		var addresses = interface_data.get("addresses", [])
		var has_ipv4 := false
		for raw_address in addresses:
			var address := str(raw_address)
			if address.is_valid_ip_address() and not address.contains(":"):
				has_ipv4 = true
				break
		if not has_ipv4:
			continue
		if _socket.join_multicast_group(MULTICAST_ADDRESS, interface_name) == OK:
			_joined_multicast_interfaces.append(interface_name)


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
		_send_query(MULTICAST_ADDRESS)
		_send_query(BROADCAST_ADDRESS)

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


func _send_query(address: String) -> void:
	if _socket.set_dest_address(address, DISCOVERY_PORT) == OK:
		_socket.put_packet(_query)

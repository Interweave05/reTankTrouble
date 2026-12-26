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
var _last_seen: Dictionary[String, int] = {}


func _ready() -> void:
	set_process(false)


static func interfaces() -> Array[Dictionary]:
	var result: Array[Dictionary] = []
	if OS.has_feature("web"):
		return result
	for device in IP.get_local_interfaces():
		var id := str(device.get("name", ""))
		if id.is_empty():
			continue
		for raw_address in device.get("addresses", []):
			var ip := str(raw_address)
			if not ip.is_valid_ip_address() or ip.contains(":") or ip == "0.0.0.0":
				continue
			# Windows 断开的适配器仍可能列出尚未生效的链路本地地址。
			if ip.begins_with("127.") or ip.begins_with("169.254."):
				continue
			result.append({"id": id, "label": str(device.get("friendly", id)), "ip": ip})
			break
	return result


func advertise_room(interface_id := "") -> Error:
	return _listen(DISCOVERY_PORT, true, interface_id)


func search_rooms(interface_id := "") -> Error:
	return _listen(0, false, interface_id)


func stop() -> void:
	set_process(false)
	# 关闭套接字会释放全部组播成员关系，即使网卡已被拔出。
	_socket.close()
	_advertising = false
	_last_seen.clear()


func _listen(port: int, advertising: bool, interface_id: String) -> Error:
	stop()
	var devices := interfaces()
	var bind_ip := "0.0.0.0"
	for device in devices:
		if device.id == interface_id:
			devices = [device]
			if not advertising:
				bind_ip = device.ip
			break
	# 主机须监听通配地址才能接收发往广播和组播地址的查询。
	var error := _socket.bind(port, bind_ip)
	if error != OK and bind_ip != "0.0.0.0":
		error = _socket.bind(port, "0.0.0.0")
	if error != OK:
		return error
	_advertising = advertising
	_next_query = 0
	_socket.set_broadcast_enabled(true)
	if advertising:
		for device in devices:
			_socket.join_multicast_group(MULTICAST_ADDRESS, device.id)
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

extends Node

signal rooms_changed(addresses: Array[String])

const DISCOVERY_PORT := 27043
const BROADCAST_ADDRESS := "255.255.255.255"
const MULTICAST_ADDRESS := "239.255.43.43"
const QUERY_INTERVAL_MS := 1200
const ROOM_TIMEOUT_MS := 4000
const PACKETS_PER_FRAME := 32

const REPLY_PREFIX := "reTankTrouble/lan/4!"
var _query := "reTankTrouble/lan/4?".to_ascii_buffer()
var _reply := (REPLY_PREFIX + str(get_instance_id()) + "-" + str(Time.get_unix_time_from_system())).to_ascii_buffer()
var _room_ids: Dictionary[String, String] = {}
var _retry := false
var _failed_sends := {}
var _socket := PacketPeerUDP.new()
var _search_sockets: Array[PacketPeerUDP] = []
var _interface_id := ""
var _devices: Array[Dictionary] = []
var _refresh_at := 0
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
	for socket in _search_sockets:
		socket.close()
	_search_sockets.clear()
	_advertising = false
	_last_seen.clear()
	_room_ids.clear()
	_failed_sends.clear()
	_retry = false


func _listen(port: int, advertising: bool, interface_id: String) -> Error:
	stop()
	_interface_id = interface_id
	_devices = interfaces()
	_refresh_at = Time.get_ticks_msec() + ROOM_TIMEOUT_MS
	var selected := _devices
	for device in _devices:
		if device.id == interface_id:
			selected = [device]
			break
	_advertising = advertising
	_next_query = 0
	if advertising:
		var error := _socket.bind(port, "0.0.0.0")
		if error != OK:
			return error
		for device in selected:
			var joined := _socket.join_multicast_group(MULTICAST_ADDRESS, device.id)
			if joined != OK:
				push_warning("网卡 %s (%s) 加入组播失败，保留广播发现：%s" % [
					device.label, device.ip, error_string(joined)])
	else:
		# 每张网卡单独收发，避免默认路由把查询全部送进虚拟网卡。
		for device in selected:
			_add_search_socket(device.ip)
		if _search_sockets.is_empty():
			_add_search_socket("0.0.0.0")
		if _search_sockets.is_empty():
			return ERR_CANT_CREATE
	set_process(true)
	return OK


func _add_search_socket(ip: String) -> void:
	var socket := PacketPeerUDP.new()
	if socket.bind(0, ip) == OK:
		socket.set_broadcast_enabled(true)
		_search_sockets.append(socket)


func _process(_delta: float) -> void:
	if Time.get_ticks_msec() >= _refresh_at:
		_refresh_at = Time.get_ticks_msec() + ROOM_TIMEOUT_MS
		if _retry or interfaces() != _devices:
			var host := _advertising
			if not host:
				_last_seen.clear()
				_emit_rooms()
			if _listen(DISCOVERY_PORT if host else 0, host, _interface_id) != OK:
				_advertising = host
				_retry = true
				set_process(true)
				return
	if _retry:
		return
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
		for socket in _search_sockets:
			_send_query(socket, MULTICAST_ADDRESS)
			_send_query(socket, BROADCAST_ADDRESS)

	var changed := false
	for socket in _search_sockets:
		for _index in range(mini(socket.get_available_packet_count(), PACKETS_PER_FRAME)):
			var packet := socket.get_packet()
			if packet.size() > 96 or socket.get_packet_port() != DISCOVERY_PORT:
				continue
			var room := packet.get_string_from_ascii()
			if not room.begins_with(REPLY_PREFIX) or room.length() == REPLY_PREFIX.length():
				continue
			var address := socket.get_packet_ip()
			if _room_ids.get(address, "") != room:
				changed = true
				_room_ids[address] = room
			_last_seen[address] = now

	for address in _last_seen.keys():
		if now - _last_seen[address] >= ROOM_TIMEOUT_MS:
			_last_seen.erase(address)
			_room_ids.erase(address)
			changed = true
	if changed:
		_emit_rooms()


func _emit_rooms() -> void:
	var addresses: Array[String] = []
	var seen := {}
	for address in _last_seen:
		var room := _room_ids[address]
		if not seen.has(room):
			seen[room] = true
			addresses.append(address)
	addresses.sort()
	rooms_changed.emit(addresses)


func _send_query(socket: PacketPeerUDP, address: String) -> void:
	var error := socket.set_dest_address(address, DISCOVERY_PORT)
	if error == OK:
		error = socket.put_packet(_query)
	if error != OK and not _failed_sends.has(address):
		_failed_sends[address] = true
		push_warning("搜房请求发送失败 %s：%s" % [address, error_string(error)])

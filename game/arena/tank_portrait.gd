@tool
extends Control

@export var hull_color := Color("#ad4238")
@export var mirrored := false


func _draw() -> void:
	var origin := Vector2(size.x, 0) if mirrored else Vector2.ZERO
	var scale_x := -size.x / 120.0 if mirrored else size.x / 120.0
	draw_set_transform(origin, 0.0, Vector2(scale_x, size.y / 58.0))

	var armor_shadow := hull_color.darkened(0.38)
	var armor_light := hull_color.lightened(0.27)
	var track := Color("#343630")
	var tire := Color("#51554b")
	var hub := Color("#b3b4a4")

	_face(Color(0.12, 0.15, 0.12, 0.11), [9, 52, 99, 52, 115, 56, 21, 56])
	_face(track, [25, 33, 89, 33, 99, 38, 93, 49, 26, 49, 20, 43])
	_face(armor_shadow, [20, 25, 38, 18, 101, 18, 107, 26, 93, 36, 22, 36])
	_face(armor_light, [20, 25, 38, 18, 101, 18, 87, 25])
	_face(hull_color, [20, 25, 87, 25, 93, 36, 22, 36])
	_face(armor_shadow, [87, 25, 101, 18, 107, 26, 93, 36])

	_face(armor_shadow, [61, 17, 115, 12, 115, 18, 62, 23])
	_face(armor_light, [61, 16, 115, 11, 115, 13, 61, 19])
	_face(track, [112, 12, 117, 11, 117, 17, 112, 18])
	_face(hull_color, [35, 17, 48, 10, 75, 10, 87, 18, 72, 26, 33, 24])
	_face(armor_light, [35, 17, 48, 10, 75, 10, 66, 17])
	_face(armor_shadow, [66, 17, 75, 10, 87, 18, 72, 26])
	draw_line(Vector2(49, 13), Vector2(61, 13), Color(1.0, 1.0, 1.0, 0.4), 1.0, true)

	_face(track, [14, 33, 83, 33, 94, 39, 91, 46, 81, 53, 17, 53, 9, 46, 9, 39])
	_face(tire, [16, 36, 81, 36, 89, 41, 87, 46, 80, 50, 18, 50, 13, 45, 13, 40])
	for x in [21, 34, 47, 60, 73, 82]:
		draw_circle(Vector2(x, 43), 4.1, hub, true, -1.0, true)
		draw_circle(Vector2(x, 43), 1.6, track, true, -1.0, true)


func _face(color: Color, coordinates: Array) -> void:
	var points := PackedVector2Array()
	for index in range(0, coordinates.size(), 2):
		points.append(Vector2(coordinates[index], coordinates[index + 1]))
	draw_colored_polygon(points, color)
